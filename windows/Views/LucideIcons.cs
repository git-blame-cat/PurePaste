using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Media;
using System.Windows.Shapes;
using Brush = System.Windows.Media.Brush;
using Path = System.Windows.Shapes.Path;

namespace PurePaste.Views;

/// <summary>
/// 与 macOS `LucideIcon.swift`、Android `LucideIcons.kt` 完全同源的 Lucide 24×24 细线条矢量图标库。
/// 零外部字体/图片依赖，直接编译进 Windows 单文件可执行程序。
/// </summary>
public static class LucideIcons
{
    public static readonly Geometry Search = Freeze("M11 3a8 8 0 1 0 0 16a8 8 0 1 0 0-16z M21 21l-4.34-4.34");
    public static readonly Geometry Star = Freeze("M11.525 2.295a0.53 0.53 0 0 1 0.95 0l2.31 4.679a2.12 2.12 0 0 0 1.595 1.16l5.166 0.756a0.53 0.53 0 0 1 0.294 0.904l-3.736 3.638a2.12 2.12 0 0 0-0.611 1.878l0.882 5.14a0.53 0.53 0 0 1-0.771 0.56l-4.618-2.428a2.12 2.12 0 0 0-1.973 0L6.396 21.01a0.53 0.53 0 0 1-0.77-0.56l0.881-5.139a2.12 2.12 0 0 0-0.611-1.879L2.16 9.795a0.53 0.53 0 0 1 0.294-0.906l5.165-0.755a2.12 2.12 0 0 0 1.597-1.16z");
    public static readonly Geometry Plus = Freeze("M5 12h14 M12 5v14");
    public static readonly Geometry X = Freeze("M18 6L6 18 M6 6l12 12");
    public static readonly Geometry Wifi = Freeze("M12 20h0.01 M2 8.82a15 15 0 0 1 20 0 M5 12.859a10 10 0 0 1 14 0 M8.5 16.429a5 5 0 0 1 7 0");
    public static readonly Geometry WifiOff = Freeze("M12 20h0.01 M8.5 16.429a5 5 0 0 1 7 0 M5 12.859a10 10 0 0 1 5.17-2.69 M19 12.859a10 10 0 0 0-2.007-1.523 M2 8.82a15 15 0 0 1 4.177-2.643 M22 8.82a15 15 0 0 0-11.288-3.764 M2 2l20 20");
    public static readonly Geometry Cloud = Freeze("M17.5 19H9a7 7 0 1 1 6.71-9h1.79a4.5 4.5 0 1 1 0 9");
    public static readonly Geometry CloudOff = Freeze("M22 22L2 2 M17.5 19H9a7 7 0 1 1 6.71-9h1.79a4.5 4.5 0 0 1 3.5 7.3");
    public static readonly Geometry ArrowUpDown = Freeze("M21 16l-4 4l-4-4 M17 20V4 M3 8l4-4l4 4 M7 4v16");
    public static readonly Geometry ListFilter = Freeze("M3 6h18 M7 12h10 M10 18h4");
    public static readonly Geometry Pin = Freeze("M12 17v5 M9 10.76a2 2 0 0 1-1.11 1.79l-1.78 0.9A2 2 0 0 0 5 15.24V16a1 1 0 0 0 1 1h12a1 1 0 0 0 1-1v-0.76a2 2 0 0 0-1.11-1.79l-1.78-0.9A2 2 0 0 1 15 10.76V7a1 1 0 0 1 1-1a2 2 0 0 0 0-4H8a2 2 0 0 0 0 4a1 1 0 0 1 1 1z");
    public static readonly Geometry MoreHorizontal = Freeze("M12 11a1 1 0 1 0 0 2a1 1 0 1 0 0-2z M19 11a1 1 0 1 0 0 2a1 1 0 1 0 0-2z M5 11a1 1 0 1 0 0 2a1 1 0 1 0 0-2z");
    public static readonly Geometry Copy = Freeze("M10 8h10a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2H10a2 2 0 0 1-2-2V10a2 2 0 0 1 2-2z M4 16c-1.1 0-2-0.9-2-2V4c0-1.1 0.9-2 2-2h10c1.1 0 2 0.9 2 2");
    public static readonly Geometry ClipboardPaste = Freeze("M9 2h6a1 1 0 0 1 1 1v2a1 1 0 0 1-1 1H9a1 1 0 0 1-1-1V3a1 1 0 0 1 1-1z M8 4H6a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h12a2 2 0 0 0 1.793-1.113 M16 4h2a2 2 0 0 1 2 2v1.344 M11 14h10 M17 18l4-4l-4-4");
    public static readonly Geometry ClipboardType = Freeze("M9 2h6a1 1 0 0 1 1 1v2a1 1 0 0 1-1 1H9a1 1 0 0 1-1-1V3a1 1 0 0 1 1-1z M16 4h2a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V6a2 2 0 0 1 2-2h2 M9 12v-1h6v1 M11 17h2 M12 11v6");
    public static readonly Geometry FileSymlink = Freeze("M4 11V4a2 2 0 0 1 2-2h8a2.4 2.4 0 0 1 1.706 0.706l3.588 3.588A2.4 2.4 0 0 1 20 8v12a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2v-3a2 2 0 0 1 2-2h7 M14 2v5a1 1 0 0 0 1 1h5 M10 18l3-3l-3-3");
    public static readonly Geometry ExternalLink = Freeze("M21 13v6a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h6 M21 3l-9 9 M15 3h6v6");
    public static readonly Geometry Mail = Freeze("M4 4h16a2 2 0 0 1 2 2v12a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V6a2 2 0 0 1 2-2z M22 7l-8.991 5.727a2 2 0 0 1-2.009 0L2 7");
    public static readonly Geometry FolderOpen = Freeze("M6 14l1.5-2.9A2 2 0 0 1 9.24 10H20a2 2 0 0 1 1.94 2.5l-1.54 6a2 2 0 0 1-1.95 1.5H4a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h3.9a2 2 0 0 1 1.69 0.9l0.81 1.2a2 2 0 0 0 1.67 0.9H18a2 2 0 0 1 2 2v2");
    public static readonly Geometry NotebookPen = Freeze("M13.4 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2v-7.4 M2 6h4 M2 10h4 M2 14h4 M2 18h4 M21.378 5.626a1 1 0 1 0-3.004-3.004l-5.01 5.012a2 2 0 0 0-0.506 0.854l-0.837 2.87a0.5 0.5 0 0 0 0.62 0.62l2.87-0.837a2 2 0 0 0 0.854-0.506z");
    public static readonly Geometry Trash2 = Freeze("M3 6h18 M19 6v14a2 2 0 0 1-2 2H7a2 2 0 0 1-2-2V6 M8 6V4a2 2 0 0 1 2-2h4a2 2 0 0 1 2 2v2 M10 11v6 M14 11v6");

    // 设置页导航与管理窗口矢量图标
    public static readonly Geometry Settings = Freeze("M12.22 2h-0.44a2 2 0 0 0-2 2v0.18a2 2 0 0 1-1 1.73l-0.43 0.25a2 2 0 0 1-2 0l-0.15-0.08a2 2 0 0 0-2.73 0.73l-0.22 0.38a2 2 0 0 0 0.73 2.73l0.15 0.1a2 2 0 0 1 1 1.72v0.51a2 2 0 0 1-1 1.74l-0.15 0.09a2 2 0 0 0-0.73 2.73l0.22 0.38a2 2 0 0 0 2.73 0.73l0.15-0.08a2 2 0 0 1 2 0l0.43 0.25a2 2 0 0 1 1 1.73V20a2 2 0 0 0 2 2h0.44a2 2 0 0 0 2-2v-0.18a2 2 0 0 1 1-1.73l0.43-0.25a2 2 0 0 1 2 0l0.15 0.08a2 2 0 0 0 2.73-0.73l0.22-0.39a2 2 0 0 0-0.73-2.73l-0.15-0.08a2 2 0 0 1-1-1.74v-0.5a2 2 0 0 1 1-1.74l0.15-0.09a2 2 0 0 0 0.73-2.73l-0.22-0.38a2 2 0 0 0-2.73-0.73l-0.15 0.08a2 2 0 0 1-2 0l-0.43-0.25a2 2 0 0 1-1-1.73V4a2 2 0 0 0-2-2z M12 9a3 3 0 1 0 0 6a3 3 0 1 0 0-6z");
    public static readonly Geometry Shield = Freeze("M20 13c0 5-3.5 7.5-7.66 8.95a1 1 0 0 1-0.67-0.01C7.5 20.5 4 18 4 13V6a1 1 0 0 1 1-1c2 0 4.5-1.2 6.24-2.72a1.17 1.17 0 0 1 1.52 0C14.51 3.81 17 5 19 5a1 1 0 0 1 1 1z");
    public static readonly Geometry Sparkles = Freeze("M9.937 15.5A2 2 0 0 0 8.5 14.063l-6.135-1.582a0.5 0.5 0 0 1 0-0.962L8.5 9.936A2 2 0 0 0 9.937 8.5l1.582-6.135a0.5 0.5 0 0 1 0.963 0L14.063 8.5A2 2 0 0 0 15.5 9.937l6.135 1.581a0.5 0.5 0 0 1 0 0.964L15.5 14.063a2 2 0 0 0-1.437 1.437l-1.582 6.135a0.5 0.5 0 0 1-0.963 0z M20 3v4 M22 5h-4 M4 17v2 M5 18H3");
    public static readonly Geometry HardDrive = Freeze("M22 12H2 M5.45 5.11L2 12v6a2 2 0 0 0 2 2h16a2 2 0 0 0 2-2v-6l-3.45-6.89A2 2 0 0 0 16.76 4H7.24a2 2 0 0 0-1.79 1.11z M6 16h0.01 M10 16h0.01");
    public static readonly Geometry RefreshCw = Freeze("M3 12a9 9 0 0 1 9-9a9.75 9.75 0 0 1 6.74 2.74L21 8 M21 3v5h-5 M21 12a9 9 0 0 1-9 9a9.75 9.75 0 0 1-6.74-2.74L3 16 M8 16H3v5");
    public static readonly Geometry Info = Freeze("M12 2a10 10 0 1 0 0 20a10 10 0 1 0 0-20z M12 16v-4 M12 8h0.01");
    public static readonly Geometry ChevronUp = Freeze("M18 15l-6-6l-6 6");
    public static readonly Geometry ChevronDown = Freeze("M6 9l6 6l6-6");
    public static readonly Geometry Check = Freeze("M20 6L9 17l-5-5");
    public static readonly Geometry CircleCheck = Freeze("M12 2a10 10 0 1 0 0 20a10 10 0 1 0 0-20z M9 12l2 2l4-4");
    public static readonly Geometry AlertTriangle = Freeze("M21.73 18l-8-14a2 2 0 0 0-3.48 0l-8 14A2 2 0 0 0 4 21h16a2 2 0 0 0 1.73-3z M12 9v4 M12 17h0.01");
    public static readonly Geometry Monitor = Freeze("M4 3h16a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2z M8 21h8 M12 17v4");
    public static readonly Geometry Smartphone = Freeze("M7 2h10a2 2 0 0 1 2 2v16a2 2 0 0 1-2 2H7a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2z M12 18h0.01");
    public static readonly Geometry Laptop = Freeze("M20 16V7a2 2 0 0 0-2-2H6a2 2 0 0 0-2 2v9 M20 16H4 M20 16l1.28 2.55a1 1 0 0 1-0.9 1.45H3.62a1 1 0 0 1-0.9-1.45L4 16");
    public static readonly Geometry Upload = Freeze("M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4 M17 8l-5-5l-5 5 M12 3v12");
    public static readonly Geometry Download = Freeze("M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4 M7 10l5 5l5-5 M12 15V3");
    public static readonly Geometry History = Freeze("M3 12a9 9 0 1 0 9-9a9.75 9.75 0 0 0-6.74 2.74L3 8 M3 3v5h5 M12 7v5l4 2");
    public static readonly Geometry PinOff = Freeze("M12 17v5 M15 9.34V7a1 1 0 0 1 1-1a2 2 0 0 0 0-4H7.89 M2 2l20 20 M9 9v1.76a2 2 0 0 1-1.11 1.79l-1.78 0.9A2 2 0 0 0 5 15.24V16a1 1 0 0 0 1 1h11");
    public static readonly Geometry Clipboard = Freeze("M8 2h8a1 1 0 0 1 1 1v2a1 1 0 0 1-1 1H8a1 1 0 0 1-1-1V3a1 1 0 0 1 1-1z M16 4h2a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V6a2 2 0 0 1 2-2h2");
    public static readonly Geometry FileText = Freeze("M15 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V7z M14 2v4a2 2 0 0 0 2 2h4 M10 9H8 M16 13H8 M16 17H8");
    public static readonly Geometry Image = Freeze("M5 3h14a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2z M9 7a2 2 0 1 0 0 4a2 2 0 1 0 0-4z M21 15l-3.086-3.086a2 2 0 0 0-2.828 0L6 21");
    public static readonly Geometry Folder = Freeze("M20 20a2 2 0 0 0 2-2V8a2 2 0 0 0-2-2h-7.9a2 2 0 0 1-1.69-0.9L9.6 3.9A2 2 0 0 0 7.93 3H4a2 2 0 0 0-2 2v13a2 2 0 0 0 2 2z");
    public static readonly Geometry Link = Freeze("M10 13a5 5 0 0 0 7.54 0.54l3-3a5 5 0 0 0-7.07-7.07l-1.72 1.71 M14 11a5 5 0 0 0-7.54-0.54l-3 3a5 5 0 0 0 7.07 7.07l1.71-1.71");
    public static readonly Geometry Palette = Freeze("M12 22a1 1 0 0 1 0-20a10 9 0 0 1 10 9a5 5 0 0 1-5 5h-2.25a1.75 1.75 0 0 0-1.4 2.8l0.3 0.4a1.75 1.75 0 0 1-1.4 2.8z");
    public static readonly Geometry ArrowDownCircle = Freeze("M12 2a10 10 0 1 0 0 20a10 10 0 1 0 0-20z M12 8v8 M8 12l4 4l4-4");
    public static readonly Geometry Zap = Freeze("M4 14a1 1 0 0 1-0.78-1.63l9.9-10.2a0.5 0.5 0 0 1 0.86 0.46l-1.92 6.02A1 1 0 0 0 13 10h7a1 1 0 0 1 0.78 1.63l-9.9 10.2a0.5 0.5 0 0 1-0.86-0.46l1.92-6.02A1 1 0 0 0 11 14z");
    public static readonly Geometry ArrowUp = Freeze("M5 12l7-7l7 7 M12 19V5");
    public static readonly Geometry ArrowDown = Freeze("M12 5v14 M19 12l-7 7l-7-7");
    public static readonly Geometry ShieldAlert = Freeze("M20 13c0 5-3.5 7.5-7.66 8.95a1 1 0 0 1-0.67-0.01C7.5 20.5 4 18 4 13V6a1 1 0 0 1 1-1c2 0 4.5-1.2 6.24-2.72a1.17 1.17 0 0 1 1.52 0C14.51 3.81 17 5 19 5a1 1 0 0 1 1 1z M12 8v4 M12 16h0.01");
    public static readonly Geometry Code = Freeze("M16 18l6-6l-6-6 M8 6l-6 6l6 6");
    public static readonly Geometry File = Freeze("M15 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V7z M14 2v4a2 2 0 0 0 2 2h4");

    private static Geometry Freeze(string data)
    {
        var g = Geometry.Parse(data);
        g.Freeze();
        return g;
    }

    public static Geometry ForName(string name) => name switch
    {
        "Search" => Search,
        "Star" => Star,
        "Plus" => Plus,
        "X" => X,
        "Wifi" => Wifi,
        "WifiOff" => WifiOff,
        "Cloud" => Cloud,
        "CloudOff" => CloudOff,
        "ArrowUpDown" => ArrowUpDown,
        "ListFilter" => ListFilter,
        "Pin" => Pin,
        "PinOff" => PinOff,
        "MoreHorizontal" => MoreHorizontal,
        "Copy" => Copy,
        "Clipboard" => Clipboard,
        "ClipboardPaste" => ClipboardPaste,
        "ClipboardType" => ClipboardType,
        "FileSymlink" => FileSymlink,
        "ExternalLink" => ExternalLink,
        "Mail" => Mail,
        "FolderOpen" => FolderOpen,
        "NotebookPen" => NotebookPen,
        "Trash2" => Trash2,
        "Settings" => Settings,
        "Shield" => Shield,
        "Sparkles" => Sparkles,
        "HardDrive" => HardDrive,
        "RefreshCw" => RefreshCw,
        "Info" => Info,
        "ChevronUp" => ChevronUp,
        "ChevronDown" => ChevronDown,
        "Check" => Check,
        "CircleCheck" => CircleCheck,
        "AlertTriangle" => AlertTriangle,
        "Monitor" => Monitor,
        "Smartphone" => Smartphone,
        "Laptop" => Laptop,
        "Upload" => Upload,
        "Download" => Download,
        "History" => History,
        "FileText" => FileText,
        "Image" => Image,
        "Folder" => Folder,
        "Link" => Link,
        "Palette" => Palette,
        "ArrowDownCircle" => ArrowDownCircle,
        "Zap" => Zap,
        "ArrowUp" => ArrowUp,
        "ArrowDown" => ArrowDown,
        "ShieldAlert" => ShieldAlert,
        "Code" => Code,
        "File" => File,
        _ => Copy,
    };
}

/// <summary>轻量 Lucide 矢量图标控件（自动跟随父级 Foreground，默认线宽 1.75）。</summary>
public sealed class LucideIcon : Viewbox
{
    public static readonly DependencyProperty DataProperty =
        DependencyProperty.Register(nameof(Data), typeof(Geometry), typeof(LucideIcon), new PropertyMetadata(null, OnVisualChanged));

    public static readonly DependencyProperty GlyphProperty =
        DependencyProperty.Register(nameof(Glyph), typeof(string), typeof(LucideIcon), new PropertyMetadata(null, OnGlyphChanged));

    public static readonly DependencyProperty SizeProperty =
        DependencyProperty.Register(nameof(Size), typeof(double), typeof(LucideIcon), new PropertyMetadata(14.0, OnSizeChanged));

    public static readonly DependencyProperty StrokeThicknessProperty =
        DependencyProperty.Register(nameof(StrokeThickness), typeof(double), typeof(LucideIcon), new PropertyMetadata(1.75, OnVisualChanged));

    public static readonly DependencyProperty IconBrushProperty =
        DependencyProperty.Register(nameof(IconBrush), typeof(Brush), typeof(LucideIcon), new PropertyMetadata(null, OnVisualChanged));

    public static readonly DependencyProperty FilledProperty =
        DependencyProperty.Register(nameof(Filled), typeof(bool), typeof(LucideIcon), new PropertyMetadata(false, OnVisualChanged));

    private readonly Path _path;

    public LucideIcon()
    {
        Width = 14.0;
        Height = 14.0;
        Stretch = Stretch.Uniform;
        VerticalAlignment = VerticalAlignment.Center;
        HorizontalAlignment = HorizontalAlignment.Center;

        _path = new Path
        {
            StrokeThickness = 1.75,
            StrokeStartLineCap = PenLineCap.Round,
            StrokeEndLineCap = PenLineCap.Round,
            StrokeLineJoin = PenLineJoin.Round,
        };
        var canvas = new Canvas { Width = 24, Height = 24 };
        canvas.Children.Add(_path);
        Child = canvas;
        Loaded += (_, _) => SyncBrush();
    }

    public Geometry? Data { get => (Geometry?)GetValue(DataProperty); set => SetValue(DataProperty, value); }
    public string? Glyph { get => (string?)GetValue(GlyphProperty); set => SetValue(GlyphProperty, value); }
    public double Size { get => (double)GetValue(SizeProperty); set => SetValue(SizeProperty, value); }
    public double StrokeThickness { get => (double)GetValue(StrokeThicknessProperty); set => SetValue(StrokeThicknessProperty, value); }
    public Brush? IconBrush { get => (Brush?)GetValue(IconBrushProperty); set => SetValue(IconBrushProperty, value); }
    public bool Filled { get => (bool)GetValue(FilledProperty); set => SetValue(FilledProperty, value); }

    private static void OnGlyphChanged(DependencyObject d, DependencyPropertyChangedEventArgs e)
    {
        if (d is LucideIcon icon && e.NewValue is string name && !string.IsNullOrEmpty(name))
        {
            icon.Data = LucideIcons.ForName(name);
        }
    }

    private static void OnSizeChanged(DependencyObject d, DependencyPropertyChangedEventArgs e)
    {
        if (d is LucideIcon icon && e.NewValue is double s)
        {
            icon.Width = s;
            icon.Height = s;
        }
    }

    private static void OnVisualChanged(DependencyObject d, DependencyPropertyChangedEventArgs e)
    {
        if (d is LucideIcon icon) icon.SyncBrush();
    }

    protected override void OnPropertyChanged(DependencyPropertyChangedEventArgs e)
    {
        base.OnPropertyChanged(e);
        if (e.Property == TextElement.ForegroundProperty) SyncBrush();
    }

    private void SyncBrush()
    {
        var brush = IconBrush ?? TextElement.GetForeground(this);
        _path.Data = Data;
        _path.StrokeThickness = StrokeThickness;
        _path.Stroke = brush;
        _path.Fill = Filled ? brush : Brushes.Transparent;
    }
}
