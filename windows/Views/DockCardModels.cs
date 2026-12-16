using System.ComponentModel;
using System.Globalization;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using Brush = System.Windows.Media.Brush;
using Color = System.Windows.Media.Color;
using ColorConverter = System.Windows.Media.ColorConverter;
using Point = System.Windows.Point;
using PurePaste.Platform;
using PurePaste.Storage;
using PurePaste.Sync;

namespace PurePaste.Views;

public sealed record CardActionModel(
    string Name,
    Geometry IconGeometry,
    Brush? IconBrush,
    Brush? HoverIconBrush = null,
    bool IsFilled = false);

public sealed class FileEntryModel(
    string name,
    string fullPath,
    ImageSource? icon,
    bool isMissingLocal,
    string searchQuery) : INotifyPropertyChanged
{
    private ImageSource? _icon = icon;
    private bool _isMissingLocal = isMissingLocal;

    public string Name { get; } = name;
    public string FullPath { get; } = fullPath;
    public string SearchQuery { get; } = searchQuery;

    public ImageSource? Icon
    {
        get => _icon;
        internal set
        {
            if (ReferenceEquals(_icon, value)) return;
            _icon = value;
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(Icon)));
        }
    }

    public bool IsMissingLocal
    {
        get => _isMissingLocal;
        internal set
        {
            if (_isMissingLocal == value) return;
            _isMissingLocal = value;
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(IsMissingLocal)));
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(NameDecorations)));
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(NameOpacity)));
        }
    }

    public TextDecorationCollection? NameDecorations => _isMissingLocal ? TextDecorations.Strikethrough : null;
    public double NameOpacity => _isMissingLocal ? 0.48 : 0.92;

    public event PropertyChangedEventHandler? PropertyChanged;
}

public sealed record GroupTabModel(string Id, string Name, string Icon, bool IsActive, bool IsDark)
{
    public bool HasHexColor => !string.IsNullOrWhiteSpace(Icon) && Icon.Trim().StartsWith('#');

    public Brush ColorDotBrush
    {
        get
        {
            if (HasHexColor)
            {
                try
                {
                    if (ColorConverter.ConvertFromString(Icon.Trim()) is Color c)
                        return UiHelpers.FrozenBrush(c);
                }
                catch { }
            }
            return UiHelpers.FrozenBrush(Color.FromRgb(0x00, 0x7A, 0xFF));
        }
    }

    public Visibility ColorDotVisibility => HasHexColor ? Visibility.Visible : Visibility.Collapsed;
    public string TextIcon => HasHexColor ? string.Empty : Icon;
    public Visibility TextIconVisibility => !HasHexColor && !string.IsNullOrWhiteSpace(Icon) ? Visibility.Visible : Visibility.Collapsed;

    public Brush TabBackground => IsActive
        ? UiHelpers.FrozenBrush(IsDark ? Color.FromArgb(0x33, 0xFF, 0xFF, 0xFF) : Color.FromRgb(0xE5, 0xE7, 0xEB))
        : Brushes.Transparent;

    public Brush TabForeground => IsActive
        ? UiHelpers.FrozenBrush(IsDark ? Color.FromRgb(0xFF, 0xFF, 0xFF) : Color.FromRgb(0x11, 0x18, 0x27))
        : UiHelpers.FrozenBrush(IsDark ? Color.FromArgb(0xD1, 0xFF, 0xFF, 0xFF) : Color.FromRgb(0x40, 0x40, 0x40));

    public FontWeight TabFontWeight => FontWeights.Medium;
}

/// <summary>有界异步 LRU 图片内存缓存：避免在 WPF UI 线程执行同步磁盘读取，后台解码并冻结 BitmapImage。</summary>
internal static class BitmapMemoryCache
{
    private const int MaxEntries = 256;
    private static readonly object Gate = new();
    private static readonly Dictionary<string, LinkedListNode<(string Key, BitmapImage? Value)>> Map = new(StringComparer.OrdinalIgnoreCase);
    private static readonly LinkedList<(string Key, BitmapImage? Value)> Lru = new();

    private static string CacheKey(string fullPath, int decodePixelWidth) =>
        decodePixelWidth > 0 ? $"{fullPath}|{decodePixelWidth}" : fullPath;

    public static bool TryGetCached(string? fullPath, out BitmapImage? value, int decodePixelWidth = 0)
    {
        value = null;
        if (string.IsNullOrWhiteSpace(fullPath)) return false;
        var key = CacheKey(fullPath, decodePixelWidth);
        lock (Gate)
        {
            if (!Map.TryGetValue(key, out var node)) return false;
            Lru.Remove(node);
            Lru.AddFirst(node);
            value = node.Value.Value;
            return true;
        }
    }

    public static Task<BitmapImage?> LoadAsync(string? fullPath, int decodePixelWidth = 0, CancellationToken ct = default)
    {
        if (string.IsNullOrWhiteSpace(fullPath)) return Task.FromResult<BitmapImage?>(null);
        if (TryGetCached(fullPath, out var cached, decodePixelWidth)) return Task.FromResult(cached);
        var key = CacheKey(fullPath, decodePixelWidth);
        return Task.Run(() =>
        {
            ct.ThrowIfCancellationRequested();
            BitmapImage? decoded = null;
            if (File.Exists(fullPath))
            {
                try
                {
                    var bytes = File.ReadAllBytes(fullPath);
                    using var ms = new MemoryStream(bytes);
                    var img = new BitmapImage();
                    img.BeginInit();
                    img.CacheOption = BitmapCacheOption.OnLoad;
                    if (decodePixelWidth > 0) img.DecodePixelWidth = decodePixelWidth;
                    img.StreamSource = ms;
                    img.EndInit();
                    img.Freeze();
                    decoded = img;
                }
                catch { }
            }
            Put(key, decoded);
            return decoded;
        }, ct);
    }

    private static void Put(string key, BitmapImage? value)
    {
        lock (Gate)
        {
            if (Map.TryGetValue(key, out var existing))
            {
                existing.Value = (key, value);
                Lru.Remove(existing);
                Lru.AddFirst(existing);
                return;
            }
            var node = new LinkedListNode<(string, BitmapImage?)>((key, value));
            Lru.AddFirst(node);
            Map[key] = node;
            while (Lru.Count > MaxEntries && Lru.Last is { } oldest)
            {
                Lru.RemoveLast();
                Map.Remove(oldest.Value.Key);
            }
        }
    }

    public static void Invalidate()
    {
        lock (Gate)
        {
            Map.Clear();
            Lru.Clear();
        }
    }
}

/// <summary>按扩展名/目录缓存系统原生文件图标（SHGetFileInfoW），线程安全且支持零 IO 缓存查询。</summary>
internal static class ShellFileIconCache
{
    private static readonly object Gate = new();
    private static readonly Dictionary<string, ImageSource?> Cache = new(StringComparer.OrdinalIgnoreCase);

    private static string KeyFor(string path, bool isDirectory)
    {
        if (isDirectory) return "<dir>";
        var ext = Path.GetExtension(path);
        return string.IsNullOrEmpty(ext) ? "<file>" : ext;
    }

    public static bool TryGetCached(string path, bool isDirectory, out ImageSource? icon)
    {
        var key = KeyFor(path, isDirectory);
        lock (Gate) return Cache.TryGetValue(key, out icon);
    }

    public static ImageSource? GetIcon(string path, bool isDirectory)
    {
        var key = KeyFor(path, isDirectory);
        lock (Gate)
        {
            if (Cache.TryGetValue(key, out var cached)) return cached;
        }

        ImageSource? icon = null;
        try
        {
            var ext = isDirectory ? string.Empty : Path.GetExtension(path);
            var attrs = isDirectory ? Win32Native.FILE_ATTRIBUTE_DIRECTORY : Win32Native.FILE_ATTRIBUTE_NORMAL;
            var flags = Win32Native.SHGFI_ICON | Win32Native.SHGFI_SMALLICON | Win32Native.SHGFI_USEFILEATTRIBUTES;
            var queryName = isDirectory ? "folder" : (string.IsNullOrEmpty(ext) ? "file" : $"file{ext}");
            if (Win32Native.SHGetFileInfo(queryName, attrs, out var info, (uint)Marshal.SizeOf<Win32Native.SHFILEINFO>(), flags) != IntPtr.Zero
                && info.hIcon != IntPtr.Zero)
            {
                try
                {
                    var bmp = Imaging.CreateBitmapSourceFromHIcon(info.hIcon, Int32Rect.Empty, BitmapSizeOptions.FromEmptyOptions());
                    bmp.Freeze();
                    icon = bmp;
                }
                finally
                {
                    _ = Win32Native.DestroyIcon(info.hIcon);
                }
            }
        }
        catch { }

        lock (Gate) Cache[key] = icon;
        return icon;
    }
}

/// <summary>支持纯色与 CSS 渐变的安全解析，用于卡片颜色大色块预览。</summary>
internal static partial class CssSwatchParser
{
    private static readonly Regex RgbRegex = BuildRgbRegex();
    private static readonly Regex HslRegex = BuildHslRegex();
    private static readonly Regex LinearGradientRegex = BuildLinearGradientRegex();
    private static readonly Regex RadialGradientRegex = BuildRadialGradientRegex();
    private static readonly Regex ColorTokenRegex = BuildColorTokenRegex();

    public static Brush? TryParseBrush(string raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return null;
        var s = raw.Trim();
        if (s.Length > 512) return null;
        if (s.Contains(';') || s.Contains('<') || s.Contains('>')
            || s.Contains("url(", StringComparison.OrdinalIgnoreCase)
            || s.Contains("expression(", StringComparison.OrdinalIgnoreCase)
            || s.Contains("javascript:", StringComparison.OrdinalIgnoreCase)
            || s.Contains("@import", StringComparison.OrdinalIgnoreCase))
            return null;

        if (!HasBalancedParens(s)) return null;

        if (TryParseSingleColor(s, out var solid))
            return UiHelpers.FrozenBrush(solid);

        if (LinearGradientRegex.IsMatch(s))
        {
            var stops = ExtractGradientStops(s);
            if (stops.Count >= 2)
            {
                var angleDeg = ParseAngleDegrees(s);
                var rad = (angleDeg - 90) * Math.PI / 180.0;
                var dx = Math.Cos(rad) * 0.5;
                var dy = Math.Sin(rad) * 0.5;
                var brush = new LinearGradientBrush
                {
                    StartPoint = new Point(0.5 - dx, 0.5 - dy),
                    EndPoint = new Point(0.5 + dx, 0.5 + dy),
                };
                for (var i = 0; i < stops.Count; i++)
                    brush.GradientStops.Add(new GradientStop(stops[i], (double)i / (stops.Count - 1)));
                brush.Freeze();
                return brush;
            }
        }

        if (RadialGradientRegex.IsMatch(s))
        {
            var stops = ExtractGradientStops(s);
            if (stops.Count >= 2)
            {
                var brush = new RadialGradientBrush
                {
                    Center = new Point(0.5, 0.5),
                    GradientOrigin = new Point(0.5, 0.5),
                    RadiusX = 0.6,
                    RadiusY = 0.6,
                };
                for (var i = 0; i < stops.Count; i++)
                    brush.GradientStops.Add(new GradientStop(stops[i], (double)i / (stops.Count - 1)));
                brush.Freeze();
                return brush;
            }
        }

        return null;
    }

    private static bool HasBalancedParens(string s)
    {
        var depth = 0;
        foreach (var ch in s)
        {
            if (ch == '(') depth++;
            else if (ch == ')') { depth--; if (depth < 0) return false; }
        }
        return depth == 0;
    }

    private static List<Color> ExtractGradientStops(string s)
    {
        var colors = new List<Color>();
        foreach (Match m in ColorTokenRegex.Matches(s))
        {
            if (TryParseSingleColor(m.Value, out var c))
                colors.Add(c);
        }
        return colors;
    }

    private static double ParseAngleDegrees(string s)
    {
        var idx = s.IndexOf("deg", StringComparison.OrdinalIgnoreCase);
        if (idx > 0)
        {
            var start = idx - 1;
            while (start >= 0 && (char.IsDigit(s[start]) || s[start] is '.' or '-' or '+')) start--;
            if (double.TryParse(s[(start + 1)..idx], NumberStyles.Float, CultureInfo.InvariantCulture, out var deg))
                return deg;
        }
        if (s.Contains("to right", StringComparison.OrdinalIgnoreCase)) return 90;
        if (s.Contains("to left", StringComparison.OrdinalIgnoreCase)) return 270;
        if (s.Contains("to top", StringComparison.OrdinalIgnoreCase)) return 0;
        return 180;
    }

    private static bool TryParseSingleColor(string raw, out Color color)
    {
        color = default;
        var s = raw.Trim();
        if (s.StartsWith('#'))
        {
            var hex = s[1..];
            if (hex.Length is 3 or 4)
            {
                var r = Convert.ToByte(new string(hex[0], 2), 16);
                var g = Convert.ToByte(new string(hex[1], 2), 16);
                var b = Convert.ToByte(new string(hex[2], 2), 16);
                var a = hex.Length == 4 ? Convert.ToByte(new string(hex[3], 2), 16) : (byte)255;
                color = Color.FromArgb(a, r, g, b);
                return true;
            }
            if (hex.Length is 6 or 8)
            {
                var r = Convert.ToByte(hex[..2], 16);
                var g = Convert.ToByte(hex[2..4], 16);
                var b = Convert.ToByte(hex[4..6], 16);
                var a = hex.Length == 8 ? Convert.ToByte(hex[6..8], 16) : (byte)255;
                color = Color.FromArgb(a, r, g, b);
                return true;
            }
            return false;
        }

        var rgb = RgbRegex.Match(s);
        if (rgb.Success)
        {
            var r = ParseByteChannel(rgb.Groups[1].Value);
            var g = ParseByteChannel(rgb.Groups[2].Value);
            var b = ParseByteChannel(rgb.Groups[3].Value);
            var a = rgb.Groups[4].Success ? ParseAlphaChannel(rgb.Groups[4].Value) : (byte)255;
            color = Color.FromArgb(a, r, g, b);
            return true;
        }

        var hsl = HslRegex.Match(s);
        if (hsl.Success)
        {
            var h = double.Parse(hsl.Groups[1].Value, CultureInfo.InvariantCulture) % 360;
            if (h < 0) h += 360;
            var sat = Math.Clamp(double.Parse(hsl.Groups[2].Value, CultureInfo.InvariantCulture) / 100.0, 0, 1);
            var lit = Math.Clamp(double.Parse(hsl.Groups[3].Value, CultureInfo.InvariantCulture) / 100.0, 0, 1);
            var a = hsl.Groups[4].Success ? ParseAlphaChannel(hsl.Groups[4].Value) : (byte)255;
            color = HslToRgb(h, sat, lit, a);
            return true;
        }

        return false;
    }

    private static byte ParseByteChannel(string v)
    {
        if (v.EndsWith('%') && double.TryParse(v[..^1], NumberStyles.Float, CultureInfo.InvariantCulture, out var pct))
            return (byte)Math.Clamp(Math.Round(pct * 2.55), 0, 255);
        return double.TryParse(v, NumberStyles.Float, CultureInfo.InvariantCulture, out var num)
            ? (byte)Math.Clamp(Math.Round(num), 0, 255) : (byte)0;
    }

    private static byte ParseAlphaChannel(string v)
    {
        if (v.EndsWith('%') && double.TryParse(v[..^1], NumberStyles.Float, CultureInfo.InvariantCulture, out var pct))
            return (byte)Math.Clamp(Math.Round(pct * 2.55), 0, 255);
        return double.TryParse(v, NumberStyles.Float, CultureInfo.InvariantCulture, out var num)
            ? (byte)Math.Clamp(Math.Round(num * 255), 0, 255) : (byte)255;
    }

    private static Color HslToRgb(double h, double s, double l, byte a)
    {
        var c = (1 - Math.Abs(2 * l - 1)) * s;
        var x = c * (1 - Math.Abs((h / 60.0) % 2 - 1));
        var m = l - c / 2;
        var (r1, g1, b1) = h switch
        {
            < 60 => (c, x, 0.0),
            < 120 => (x, c, 0.0),
            < 180 => (0.0, c, x),
            < 240 => (0.0, x, c),
            < 300 => (x, 0.0, c),
            _ => (c, 0.0, x)
        };
        return Color.FromArgb(a,
            (byte)Math.Clamp(Math.Round((r1 + m) * 255), 0, 255),
            (byte)Math.Clamp(Math.Round((g1 + m) * 255), 0, 255),
            (byte)Math.Clamp(Math.Round((b1 + m) * 255), 0, 255));
    }

    [GeneratedRegex(@"^rgba?\(\s*([0-9.]+%?)\s*[,\s]\s*([0-9.]+%?)\s*[,\s]\s*([0-9.]+%?)(?:\s*[,/]\s*([0-9.]+%?))?\s*\)$", RegexOptions.IgnoreCase)]
    private static partial Regex BuildRgbRegex();

    [GeneratedRegex(@"^hsla?\(\s*(-?[0-9.]+)(?:deg)?\s*[,\s]\s*([0-9.]+)%\s*[,\s]\s*([0-9.]+)%(?:\s*[,/]\s*([0-9.]+%?))?\s*\)$", RegexOptions.IgnoreCase)]
    private static partial Regex BuildHslRegex();

    [GeneratedRegex(@"^(?:repeating-)?linear-gradient\(", RegexOptions.IgnoreCase)]
    private static partial Regex BuildLinearGradientRegex();

    [GeneratedRegex(@"^(?:repeating-)?(?:radial|conic)-gradient\(", RegexOptions.IgnoreCase)]
    private static partial Regex BuildRadialGradientRegex();

    [GeneratedRegex(@"#[0-9a-fA-F]{3,8}|rgba?\([^)]+\)|hsla?\([^)]+\)", RegexOptions.IgnoreCase)]
    private static partial Regex BuildColorTokenRegex();
}

public sealed class ClipboardCardModel : INotifyPropertyChanged
{
    private static readonly HashSet<string> ImageExtensions = new(StringComparer.OrdinalIgnoreCase)
    {
        ".png", ".jpg", ".jpeg", ".webp", ".gif", ".bmp", ".ico", ".tif", ".tiff"
    };

    private static readonly Brush DangerBrush = UiHelpers.FrozenBrush(Color.FromRgb(0xFF, 0x4D, 0x4F));
    private static readonly Brush SuccessBrush = UiHelpers.FrozenBrush(Color.FromRgb(0x52, 0xC4, 0x1A));
    private static readonly Brush AmberBrush = UiHelpers.FrozenBrush(Color.FromRgb(0xF5, 0x9E, 0x0B));
    private static readonly Brush AccentBlueBrush = UiHelpers.FrozenBrush(Color.FromRgb(0x16, 0x77, 0xFF));
    private static readonly Brush MutedActionLight = UiHelpers.FrozenBrush(Color.FromArgb(0x73, 0x17, 0x17, 0x17));
    private static readonly Brush MutedActionDark = UiHelpers.FrozenBrush(Color.FromArgb(0x78, 0xFF, 0xFF, 0xFF));
    private static readonly Brush HoverActionLight = UiHelpers.FrozenBrush(Color.FromArgb(0xD9, 0x17, 0x17, 0x17));
    private static readonly Brush HoverActionDark = UiHelpers.FrozenBrush(Color.FromArgb(0xE6, 0xFF, 0xFF, 0xFF));
    private static readonly Brush LightCardBg = UiHelpers.FrozenBrush(Color.FromRgb(0xFF, 0xFF, 0xFF));
    private static readonly Brush DarkCardBg = UiHelpers.FrozenBrush(Color.FromRgb(0x26, 0x26, 0x26));
    private static readonly Brush LightCheckerboard = CreateCheckerboard(Color.FromRgb(0xF4, 0xF4, 0xF5), Color.FromRgb(0xFF, 0xFF, 0xFF));
    private static readonly Brush DarkCheckerboard = CreateCheckerboard(Color.FromRgb(0x2B, 0x2B, 0x30), Color.FromRgb(0x23, 0x23, 0x27));
    private static readonly Brush LightBodyText = UiHelpers.FrozenBrush(Color.FromRgb(0x17, 0x17, 0x17));
    private static readonly Brush DarkBodyText = UiHelpers.FrozenBrush(Color.FromRgb(0xF5, 0xF5, 0xF5));

    private static readonly string[] TransferChangedProps =
    [
        nameof(IsLiveDownloading), nameof(IsLiveTransferring), nameof(CanCancelTransfer),
        nameof(ActiveTransferProgress), nameof(ActiveTransferLeftText), nameof(ActiveTransferRightText),
        nameof(ActiveTransferVisibility), nameof(ImageOverlayTransferVisibility), nameof(InlineTransferVisibility),
        nameof(CanCancelTransferVisibility), nameof(RemoteActionVisibility),
        nameof(LanStatus), nameof(LanBadgeBrush), nameof(LanTooltip), nameof(LanClickable), nameof(LanCursor),
        nameof(HubStatus), nameof(HubBadgeBrush), nameof(HubTooltip), nameof(HubClickable), nameof(HubCursor),
    ];

    private bool _isSelected;
    private bool _isHovered;
    private bool _isFooterHovered;
    private bool _isCopiedFeedback;
    private bool _isCtrlLinkActive;
    private int _index;
    private BitmapImage? _sourceAppIcon;
    private BitmapImage? _thumbnailImage;
    private readonly RuntimeSettings _settings;
    private readonly bool _hasOnlineLanPeer;
    private readonly string _localDeviceId;
    private readonly bool _isDark;
    private bool _isSingleImageFile;

    public ClipboardCardRow Row { get; }
    public string Id => Row.Id;
    public string TypeLabel => Row.SubKind switch
    {
        "html" or "rtf" => "富文本",
        "url" => "链接",
        "email" => "邮箱",
        "color" => "颜色",
        "path" => "路径",
        _ => Row.Kind switch { "text" => "文本", "image" => "图片", _ => "文件" }
    };

    public string FallbackHeaderGlyph => Row.SubKind switch
    {
        "url" => "Link",
        "email" => "Mail",
        "color" => "Palette",
        _ => Row.Kind switch
        {
            "image" => "Image",
            "files" => "Folder",
            _ => "FileText"
        }
    };

    public string Subtitle { get; }
    public string SourceTooltip { get; }
    public string DisplaySummary { get; }
    public string NoteText => Row.Note ?? string.Empty;
    public bool HasNote => !string.IsNullOrWhiteSpace(Row.Note);
    public Visibility NoteViewVisibility => HasNote && !(_isHovered && _settings.ShowOriginalPreview)
        ? Visibility.Visible
        : Visibility.Collapsed;
    public Visibility ContentBodyVisibility => NoteViewVisibility == Visibility.Visible
        ? Visibility.Collapsed
        : Visibility.Visible;

    public Visibility PinnedVisibility => Row.IsPinned ? Visibility.Visible : Visibility.Collapsed;
    public Visibility FavoriteVisibility => Row.IsFavorite ? Visibility.Visible : Visibility.Collapsed;
    public string? CompactMetaText { get; }
    public Visibility CompactMetaVisibility => string.IsNullOrWhiteSpace(CompactMetaText) ? Visibility.Collapsed : Visibility.Visible;
    public string FullMetaTooltip { get; }
    public string UseCountLabel => $"{Row.UseCount} ·";
    public string UseCountTooltip => $"已使用 {Row.UseCount} 次";
    public string AccentStart => Row.AccentStart ?? Row.Kind switch
    {
        "image" => "#0D9488",
        "files" => "#EA580C",
        _ => "#2563EB"
    };
    public string AccentEnd => Row.AccentEnd ?? Row.Kind switch
    {
        "image" => "#14B8A6",
        "files" => "#F97316",
        _ => "#3B82F6"
    };
    public Brush AccentStartBrush { get; }
    public Brush AccentGlowBrush { get; }
    public Brush SelectedBorderBrush { get; }
    public Brush IdleBorderBrush { get; }
    public bool IsDarkTheme => _isDark;
    public Brush ShadowCasterBackground => _isDark ? DarkCardBg : LightCardBg;
    public Brush CardBodyBackground => (Row.Kind == "image" || _isSingleImageFile)
        ? (_isDark ? DarkCheckerboard : LightCheckerboard)
        : (_isDark ? DarkCardBg : LightCardBg);
    public Brush BodyTextBrush => _isDark ? DarkBodyText : LightBodyText;

    public BitmapImage? SourceAppIcon
    {
        get => _sourceAppIcon;
        private set
        {
            if (ReferenceEquals(_sourceAppIcon, value)) return;
            _sourceAppIcon = value;
            Changed();
            Changed(nameof(RealIconVisibility));
            Changed(nameof(FallbackIconVisibility));
        }
    }
    public Visibility RealIconVisibility => SourceAppIcon is not null ? Visibility.Visible : Visibility.Collapsed;
    public Visibility FallbackIconVisibility => SourceAppIcon is null ? Visibility.Visible : Visibility.Collapsed;

    public BitmapImage? ThumbnailImage
    {
        get => _thumbnailImage;
        private set
        {
            if (ReferenceEquals(_thumbnailImage, value)) return;
            _thumbnailImage = value;
            Changed();
            Changed(nameof(ImageVisibility));
            Changed(nameof(CardBodyBackground));
            Changed(nameof(ImageOverlayTransferVisibility));
            Changed(nameof(InlineTransferVisibility));
            Changed(nameof(FilesListVisibility));
            Changed(nameof(TextVisibility));
        }
    }
    public Visibility ImageVisibility => (Row.Kind == "image" || _isSingleImageFile) && ThumbnailImage is not null
        ? Visibility.Visible
        : Visibility.Collapsed;

    public Brush? ColorSwatchBrush { get; }
    public Visibility ColorVisibility => ColorSwatchBrush is not null ? Visibility.Visible : Visibility.Collapsed;

    public IReadOnlyList<FileEntryModel> FileEntries { get; }
    public int OverflowFileCount { get; }
    public string OverflowFileLabel => OverflowFileCount > 0 ? $"+{OverflowFileCount} 项更多文件" : string.Empty;
    public Visibility OverflowFileVisibility => OverflowFileCount > 0 ? Visibility.Visible : Visibility.Collapsed;
    public Visibility FilesListVisibility => Row.Kind == "files" && ImageVisibility == Visibility.Collapsed && FileEntries.Count > 0
        ? Visibility.Visible
        : Visibility.Collapsed;

    public Visibility TextVisibility => ImageVisibility == Visibility.Collapsed
        && ColorVisibility == Visibility.Collapsed
        && FilesListVisibility == Visibility.Collapsed
        ? Visibility.Visible
        : Visibility.Collapsed;

    public string SearchQuery { get; }
    public CardStatusOutput LanStatus { get; private set; } = default!;
    public CardStatusOutput HubStatus { get; private set; } = default!;
    public Geometry LanIconGeometry => LucideIcons.Wifi;
    public Brush LanBadgeBrush => BadgeBrush(LanStatus.Status);
    public string LanTooltip => LanStatus.Tooltip;
    public bool LanClickable => LanStatus.Action != CardSyncAction.None;
    public System.Windows.Input.Cursor LanCursor => LanClickable ? System.Windows.Input.Cursors.Hand : System.Windows.Input.Cursors.Arrow;

    public Geometry HubIconGeometry => LucideIcons.Cloud;
    public Brush HubBadgeBrush => BadgeBrush(HubStatus.Status);
    public string HubTooltip => HubStatus.Tooltip;
    public bool HubClickable => HubStatus.Action != CardSyncAction.None;
    public System.Windows.Input.Cursor HubCursor => HubClickable ? System.Windows.Input.Cursors.Hand : System.Windows.Input.Cursors.Arrow;

    public bool IsLiveDownloading { get; private set; }
    public bool IsLiveTransferring { get; private set; }
    public bool CanCancelTransfer { get; private set; }
    public double ActiveTransferProgress { get; private set; }
    public string ActiveTransferLeftText { get; private set; } = string.Empty;
    public string ActiveTransferRightText { get; private set; } = string.Empty;
    public Visibility ActiveTransferVisibility => IsLiveTransferring ? Visibility.Visible : Visibility.Collapsed;
    public Visibility ImageOverlayTransferVisibility => IsLiveTransferring && ImageVisibility == Visibility.Visible
        ? Visibility.Visible
        : Visibility.Collapsed;
    public Visibility InlineTransferVisibility => IsLiveTransferring && ImageVisibility != Visibility.Visible
        ? Visibility.Visible
        : Visibility.Collapsed;
    public Visibility CanCancelTransferVisibility => CanCancelTransfer ? Visibility.Visible : Visibility.Collapsed;
    public string RemoteActionText => Row.RemoteFileState == "failed"
        ? "下载失败 · 点击重试"
        : Row.SizeBytes > 0
            ? $"远端文件 · 点击下载 ({UiHelpers.FormatBytes(Row.SizeBytes.Value)})"
            : "远端文件 · 点击下载";
    public Brush RemoteActionForeground => Row.RemoteFileState == "failed" ? DangerBrush : AccentBlueBrush;
    public Brush RemoteActionBackground => Row.RemoteFileState == "failed"
        ? UiHelpers.FrozenBrush(Color.FromArgb(0x1A, 0xEF, 0x44, 0x44))
        : UiHelpers.FrozenBrush(Color.FromArgb(0x1A, 0x00, 0x7A, 0xFF));
    public Visibility RemoteActionVisibility => Row.RemoteFileState is null || IsLiveTransferring
        ? Visibility.Collapsed
        : Visibility.Visible;

    public IReadOnlyList<CardActionModel> Actions { get; private set; } = [];
    public bool AlwaysShowActions { get; }
    public Visibility ActionsVisibility => _isFooterHovered || AlwaysShowActions ? Visibility.Visible : Visibility.Collapsed;
    public Visibility ShortcutHintVisibility => _index < 10 && (!_isFooterHovered || AlwaysShowActions)
        ? Visibility.Visible
        : Visibility.Collapsed;
    public string ShortcutHintNumber => _index == 9 ? "0" : (_index + 1).ToString(CultureInfo.InvariantCulture);

    public bool IsActionableLink => Row.Kind == "text"
        && Row.SubKind is "url" or "email"
        && !(Row.IsSensitive && _settings.RedactSecrets);

    public bool IsCtrlLinkActive => _isCtrlLinkActive && IsActionableLink;
    public System.Windows.Input.Cursor LinkCursor => IsCtrlLinkActive ? System.Windows.Input.Cursors.Hand : System.Windows.Input.Cursors.Arrow;
    public string? LinkTooltip => !IsCtrlLinkActive
        ? null
        : Row.SubKind == "email" ? "按住 Ctrl 点击写邮件" : "按住 Ctrl 点击打开链接";

    public bool IsHovered => _isHovered;

    public Thickness CardContainerMargin => _index == 0
        ? new Thickness(22, 16, 0, 10)
        : new Thickness(0, 16, 0, 10);

    public int Index
    {
        get => _index;
        set
        {
            if (_index == value) return;
            _index = value;
            Changed();
            Changed(nameof(CardContainerMargin));
            Changed(nameof(ShortcutHintVisibility));
            Changed(nameof(ShortcutHintNumber));
        }
    }

    public bool IsSelected
    {
        get => _isSelected;
        set
        {
            if (_isSelected == value) return;
            _isSelected = value;
            Changed();
        }
    }

    public ClipboardCardModel(
        ClipboardCardRow row,
        RuntimeSettings settings,
        string dataRoot,
        string searchQuery,
        bool hasOnlineLanPeer,
        LiveTransferState? liveTransfer,
        string localDeviceId,
        bool isDark,
        int index)
    {
        Row = row;
        _settings = settings;
        _hasOnlineLanPeer = hasOnlineLanPeer;
        _localDeviceId = localDeviceId;
        _isDark = isDark;
        _index = index;
        SearchQuery = searchQuery;
        ApplyLiveTransfer(liveTransfer, notify: false);

        var accentColor = ParseAccentColor(AccentStart);
        AccentStartBrush = UiHelpers.FrozenBrush(accentColor);
        AccentGlowBrush = UiHelpers.FrozenBrush(Color.FromArgb(isDark ? (byte)0x80 : (byte)0x57, accentColor.R, accentColor.G, accentColor.B));
        SelectedBorderBrush = isDark
            ? UiHelpers.FrozenBrush(Color.FromArgb(0x47, 0xFF, 0xFF, 0xFF))
            : UiHelpers.FrozenBrush(Color.FromArgb(0x52, accentColor.R, accentColor.G, accentColor.B));
        IdleBorderBrush = isDark
            ? UiHelpers.FrozenBrush(Color.FromArgb(0x14, 0xFF, 0xFF, 0xFF))
            : UiHelpers.FrozenBrush(Color.FromArgb(0x0D, 0x00, 0x00, 0x00));
        var rootPrefix = Path.GetFullPath(dataRoot) + Path.DirectorySeparatorChar;
        var isLocalDevice = string.Equals(row.ContentDeviceId, localDeviceId, StringComparison.OrdinalIgnoreCase);
        var deviceLabel = isLocalDevice ? "本机" : row.ContentDeviceName;
        Subtitle = $"{UiHelpers.FriendlyCardTime(row.UpdatedAt)} · {deviceLabel}";
        SourceTooltip = $"{row.SourceAppName} · {deviceLabel}";

        DisplaySummary = row.IsSensitive && settings.RedactSecrets
            ? "••••••••••••••••（敏感内容已脱敏）"
            : row.Kind == "files"
                ? string.Join(Environment.NewLine, row.Summary.Split('\n').Take(Math.Max(1, settings.FileCardItemLimit)))
                : row.Summary;

        // 文件条目解析（严禁在 UI 线程同步调 File.Exists / Directory.Exists / SHGetFileInfoW，全部后台探测后异步更新）
        var parsedFiles = new List<FileEntryModel>();
        if (row.Kind == "files")
        {
            var paths = ParseFilePaths(row.FilesJson);
            var limit = Math.Max(1, settings.FileCardItemLimit);
            var remoteUnready = row.RemoteFileState is not null;
            var isSingleImageCandidate = paths.Count == 1 && !remoteUnready
                && ImageExtensions.Contains(Path.GetExtension(paths[0]));

            if (isSingleImageCandidate && BitmapMemoryCache.TryGetCached(paths[0], out var cachedSingle, decodePixelWidth: 480)
                && cachedSingle is not null)
            {
                _isSingleImageFile = true;
                _thumbnailImage = cachedSingle;
            }

            foreach (var path in paths.Take(limit))
            {
                var name = Path.GetFileName(path.TrimEnd('\\', '/'));
                if (string.IsNullOrEmpty(name)) name = path;
                _ = ShellFileIconCache.TryGetCached(path, isDirectory: false, out var cachedIcon);
                parsedFiles.Add(new FileEntryModel(name, path, cachedIcon, isMissingLocal: false, searchQuery));
            }
            OverflowFileCount = Math.Max(0, paths.Count - limit);

            if (parsedFiles.Count > 0 || isSingleImageCandidate)
                ResolveFileEntriesAsync(parsedFiles, paths, remoteUnready, isSingleImageCandidate);
        }
        FileEntries = parsedFiles;

        // 紧凑底栏元信息（1:1 对齐 macOS / EcoPaste）
        var sizeText = row.SizeBytes > 0 ? UiHelpers.FormatBytes(row.SizeBytes.Value) : null;
        if (row.SubKind == "color")
        {
            CompactMetaText = null;
            FullMetaTooltip = "颜色";
        }
        else if (row.Kind == "image")
        {
            CompactMetaText = row.Width > 0 && row.Height > 0 ? $"{row.Width} × {row.Height} ·" : "图片 ·";
            FullMetaTooltip = sizeText is not null ? $"{CompactMetaText.TrimEnd(' ', '·')} · {sizeText}" : CompactMetaText.TrimEnd(' ', '·');
        }
        else if (row.Kind == "files")
        {
            var totalFiles = FileEntries.Count + OverflowFileCount;
            var label = totalFiles == 1 && sizeText is not null
                ? sizeText
                : sizeText is not null ? $"{Math.Max(1, totalFiles)} 项 · {sizeText}" : $"{Math.Max(1, totalFiles)} 项";
            CompactMetaText = $"{label} ·";
            FullMetaTooltip = label;
        }
        else if (row.SubKind == "url")
        {
            var host = ExtractHost(row.Summary);
            CompactMetaText = $"{host ?? "网页"} ·";
            FullMetaTooltip = host ?? "网页";
        }
        else
        {
            var chars = row.TextCharCount > 0 ? row.TextCharCount : row.Summary.Length;
            CompactMetaText = $"{chars} 字 ·";
            FullMetaTooltip = $"{chars} 个字符";
        }

        if (!string.IsNullOrWhiteSpace(row.SourceAppIconHash))
        {
            var iconPath = Path.Combine(dataRoot, "app-icons", row.SourceAppIconHash + ".png");
            if (BitmapMemoryCache.TryGetCached(iconPath, out var cachedIcon, decodePixelWidth: 120))
                _sourceAppIcon = cachedIcon;
            else
                LoadImageAsync(iconPath, 120, img => SourceAppIcon = img);
        }

        if (row.Kind == "image" && !string.IsNullOrWhiteSpace(row.ThumbnailFile))
        {
            var full = Path.GetFullPath(Path.Combine(dataRoot, row.ThumbnailFile));
            if (full.StartsWith(rootPrefix, StringComparison.OrdinalIgnoreCase))
            {
                if (BitmapMemoryCache.TryGetCached(full, out var cachedThumb, decodePixelWidth: 480))
                    _thumbnailImage = cachedThumb;
                else
                    LoadImageAsync(full, 480, img => ThumbnailImage = img);
            }
        }

        if (row.SubKind == "color" && !(row.IsSensitive && settings.RedactSecrets))
            ColorSwatchBrush = CssSwatchParser.TryParseBrush(row.Summary);

        AlwaysShowActions = settings.AlwaysShowCardActions;
        RebuildActions();
    }

    private void RebuildActions()
    {
        var muted = _isDark ? MutedActionDark : MutedActionLight;
        var hoverNormal = _isDark ? HoverActionDark : HoverActionLight;
        Actions =
        [
            new("复制", _isCopiedFeedback ? LucideIcons.CircleCheck : LucideIcons.Copy,
                _isCopiedFeedback ? SuccessBrush : muted,
                _isCopiedFeedback ? SuccessBrush : hoverNormal),
            new("收藏", LucideIcons.Star,
                Row.IsFavorite ? AmberBrush : muted,
                Row.IsFavorite ? AmberBrush : hoverNormal,
                IsFilled: Row.IsFavorite),
            new("置顶", LucideIcons.Pin,
                Row.IsPinned ? AccentBlueBrush : muted,
                Row.IsPinned ? AccentBlueBrush : hoverNormal),
            new("删除", LucideIcons.Trash2, muted, DangerBrush),
        ];
    }

    public void SetCopiedFeedback(bool value)
    {
        if (_isCopiedFeedback == value) return;
        _isCopiedFeedback = value;
        RebuildActions();
        Changed(nameof(Actions));
    }

    public void SetCtrlLinkActive(bool ctrlDown)
    {
        var next = ctrlDown && IsActionableLink;
        if (_isCtrlLinkActive == next) return;
        _isCtrlLinkActive = next;
        Changed(nameof(IsCtrlLinkActive));
        Changed(nameof(LinkCursor));
        Changed(nameof(LinkTooltip));
    }

    public void SetHovered(bool value)
    {
        if (_isHovered == value) return;
        _isHovered = value;
        Changed(nameof(IsHovered));
        if (HasNote && _settings.ShowOriginalPreview)
        {
            Changed(nameof(NoteViewVisibility));
            Changed(nameof(ContentBodyVisibility));
        }
    }

    public void SetFooterHovered(bool value)
    {
        if (_isFooterHovered == value) return;
        _isFooterHovered = value;
        Changed(nameof(ActionsVisibility));
        Changed(nameof(ShortcutHintVisibility));
    }

    public bool MatchesSnapshot(ClipboardCardRow row, RuntimeSettings settings, string searchQuery, bool hasOnlineLanPeer, bool isDark) =>
        Row.Equals(row)
        && _hasOnlineLanPeer == hasOnlineLanPeer
        && _isDark == isDark
        && string.Equals(SearchQuery, searchQuery, StringComparison.Ordinal)
        && ReferenceEquals(_settings, settings);

    private static List<string> ParseFilePaths(string? filesJson)
    {
        if (string.IsNullOrWhiteSpace(filesJson)) return [];
        try
        {
            return JsonSerializer.Deserialize<List<string>>(filesJson) ?? [];
        }
        catch
        {
            return [];
        }
    }

    private static string? ExtractHost(string summary)
    {
        var raw = summary.Trim();
        var normalized = raw.StartsWith("http://", StringComparison.OrdinalIgnoreCase)
            || raw.StartsWith("https://", StringComparison.OrdinalIgnoreCase)
            ? raw
            : "https://" + raw;
        if (Uri.TryCreate(normalized, UriKind.Absolute, out var uri) && !string.IsNullOrEmpty(uri.Host))
            return uri.Host.StartsWith("www.", StringComparison.OrdinalIgnoreCase) ? uri.Host[4..] : uri.Host;
        return null;
    }

    private static Color ParseAccentColor(string hex)
    {
        try
        {
            if (ColorConverter.ConvertFromString(hex) is Color c)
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
            TileMode = TileMode.Tile
        };
        brush.Freeze();
        return brush;
    }

    private void ResolveFileEntriesAsync(
        List<FileEntryModel> entries,
        List<string> paths,
        bool remoteUnready,
        bool isSingleImageCandidate)
    {
        var dispatcher = Application.Current?.Dispatcher;
        _ = Task.Run(async () =>
        {
            BitmapImage? singleImage = null;
            if (isSingleImageCandidate && !_isSingleImageFile && File.Exists(paths[0]))
                singleImage = await BitmapMemoryCache.LoadAsync(paths[0], 480).ConfigureAwait(false);

            var updates = new (FileEntryModel Entry, ImageSource? Icon, bool MissingLocal)[entries.Count];
            for (var i = 0; i < entries.Count; i++)
            {
                var entry = entries[i];
                var isDir = Directory.Exists(entry.FullPath);
                var exists = isDir || File.Exists(entry.FullPath);
                var missingLocal = !exists && !remoteUnready;
                var icon = ShellFileIconCache.GetIcon(entry.FullPath, isDir);
                updates[i] = (entry, icon, missingLocal);
            }

            void Apply()
            {
                foreach (var (entry, icon, missingLocal) in updates)
                {
                    if (icon is not null) entry.Icon = icon;
                    entry.IsMissingLocal = missingLocal;
                }
                if (singleImage is not null)
                {
                    _isSingleImageFile = true;
                    ThumbnailImage = singleImage;
                }
            }

            if (dispatcher is not null && !dispatcher.CheckAccess())
                _ = dispatcher.BeginInvoke(Apply, DispatcherPriority.Background);
            else
                Apply();
        });
    }

    private static void LoadImageAsync(string fullPath, int decodePixelWidth, Action<BitmapImage?> assign)
    {
        var dispatcher = Application.Current?.Dispatcher;
        _ = BitmapMemoryCache.LoadAsync(fullPath, decodePixelWidth).ContinueWith(t =>
        {
            if (t.Status != TaskStatus.RanToCompletion || t.Result is null) return;
            var bmp = t.Result;
            if (dispatcher is not null && !dispatcher.CheckAccess())
                dispatcher.BeginInvoke(() => assign(bmp), DispatcherPriority.Background);
            else
                assign(bmp);
        }, TaskScheduler.Default);
    }

    public event PropertyChangedEventHandler? PropertyChanged;
    private void Changed([CallerMemberName] string? name = null) =>
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(name));

    private Brush BadgeBrush(CardSyncStatus status) => UiHelpers.FrozenBrush(status switch
    {
        CardSyncStatus.Complete => _isDark ? Color.FromRgb(0x49, 0xAA, 0x19) : Color.FromRgb(0x52, 0xC4, 0x1A),
        CardSyncStatus.Metadata or CardSyncStatus.Syncing => Color.FromRgb(0x16, 0x77, 0xFF),
        CardSyncStatus.Queued => _isDark ? Color.FromArgb(0xA6, 0xFF, 0xFF, 0xFF) : Color.FromArgb(0xA6, 0x17, 0x17, 0x17),
        CardSyncStatus.Error => Color.FromRgb(0xFF, 0x4D, 0x4F),
        _ => _isDark ? Color.FromArgb(0x73, 0xFF, 0xFF, 0xFF) : Color.FromArgb(0x73, 0x17, 0x17, 0x17)
    });

    public void ApplyLiveTransfer(LiveTransferState? liveTransfer, bool notify)
    {
        IsLiveDownloading = liveTransfer is { Direction: "download", State: "running" or "pending" };
        IsLiveTransferring = liveTransfer is { State: "running" or "pending" };
        CanCancelTransfer = IsLiveTransferring && liveTransfer is not null && !liveTransfer.TransferId.StartsWith("lan-serve:", StringComparison.Ordinal);
        ActiveTransferProgress = IsLiveTransferring ? Math.Clamp(liveTransfer!.Progress, 0.02, 1.0) : 0;
        if (IsLiveTransferring && liveTransfer is not null)
        {
            var route = liveTransfer.SourceKind == "lan" ? "局域网" : "云端";
            var action = liveTransfer.Direction == "download" ? "下载" : (liveTransfer.SourceKind == "lan" ? "发送" : "上传");
            var arrow = liveTransfer.Direction == "upload" ? "↑" : "↓";
            ActiveTransferLeftText = $"{arrow} {route}{action}";
            var pct = (int)Math.Round(liveTransfer.Progress * 100);
            var speed = liveTransfer.FormattedSpeed();
            ActiveTransferRightText = speed is not null ? $"{pct}% · {speed}" : $"{pct}%";
        }
        else
        {
            ActiveTransferLeftText = string.Empty;
            ActiveTransferRightText = string.Empty;
        }

        var eligible = Row.SyncEligible && (!Row.IsSensitive || _settings.SyncSensitive);
        var lanActive = liveTransfer is { SourceKind: "lan" } ? liveTransfer : null;
        var hubActive = liveTransfer is { SourceKind: "hub" } ? liveTransfer : null;
        var baseInput = new CardStatusInput(
            ChannelEnabled: _settings.EffectiveLanEnabled,
            IsEligible: eligible,
            HasOnlinePeer: _hasOnlineLanPeer,
            PrepState: Row.PrepState,
            PrepError: Row.PrepError,
            Origin: Row.SyncOrigin,
            HasRequiredBlob: Row.HasRequiredBlob,
            LocalAvailable: Row.BlobLocalAvailable,
            LocalState: Row.LocalState,
            CloudBlobPolicy: Row.CloudBlobPolicy,
            CloudBlobAvailable: Row.BlobCloudAvailable,
            PushedUpToDate: Row.LanPushedUpToDate,
            ConfirmedContent: Row.LanConfirmedContent,
            AnyPeerError: Row.LanLastError,
            ActiveTransferDirection: lanActive?.Direction,
            ActiveTransferProgress: lanActive?.Progress);

        LanStatus = CardStatusProjection.ProjectLan(baseInput);
        HubStatus = CardStatusProjection.ProjectHub(baseInput with
        {
            ChannelEnabled = _settings.EffectiveHubEnabled,
            HasOnlinePeer = true,
            PushedUpToDate = Row.HubPushedUpToDate,
            ConfirmedContent = Row.HubConfirmedContent,
            AnyPeerError = Row.HubLastError,
            ActiveTransferDirection = hubActive?.Direction,
            ActiveTransferProgress = hubActive?.Progress
        });

        if (!notify) return;
        foreach (var prop in TransferChangedProps) Changed(prop);
    }
}
