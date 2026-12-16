using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Net;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Effects;
using System.Windows.Threading;
using Brush = System.Windows.Media.Brush;
using Color = System.Windows.Media.Color;
using Cursors = System.Windows.Input.Cursors;
using Path = System.IO.Path;
using Point = System.Windows.Point;
using PurePaste.Platform;
using PurePaste.Storage;

namespace PurePaste.Views;

/// <summary>悬停和空格共用的独立圆角玻璃预览窗。悬停不激活，空格预览支持选取、滚动和左右切换。</summary>
public sealed class DockPreviewWindow : Window
{
    private const double ShadowInsetX = 28;
    private const double ShadowInsetTop = 20;
    private const double ShadowInsetBottom = 36;
    private const double CardCornerRadius = 22;

    private readonly App _app;
    private readonly DockWindow _ownerDock;
    private readonly Func<ClipboardDetailRow, Task> _onCopy;
    private readonly bool _nonActivating;
    private readonly Image _backdropImage = new() { Stretch = Stretch.Fill };
    private readonly Border _tint = new() { IsHitTestVisible = false };
    private CapturedBackdropBuffer? _backdropRaw;
    private Point _backdropOrigin;
    private int _blurRadius;
    private int _tintOpacity;
    private readonly DockPanel _headerPanel;
    private readonly Grid _contentHost;
    private readonly TextBlock _footerText;
    private readonly bool _dark;

    private ClipboardCardRow _card => ((ClipboardCardModel)DataContext).Row;
    private ClipboardDetailRow _detail;
    private bool _renderHtml;
    private bool _copiedFeedback;
    private int _loadGeneration;

    public string CurrentItemId => _detail.Id;
    public bool IsInteractive => !_nonActivating;

    public DockPreviewWindow(
        App app,
        DockWindow ownerDock,
        RuntimeSettings settings,
        ClipboardCardModel card,
        ClipboardDetailRow detail,
        Func<ClipboardDetailRow, Task> onCopy,
        bool nonActivating)
    {
        _app = app;
        _ownerDock = ownerDock;
        DataContext = card;
        _detail = detail;
        _onCopy = onCopy;
        _nonActivating = nonActivating;
        _dark = WindowMaterialService.IsDarkMode();

        Owner = ownerDock;
        WindowStyle = WindowStyle.None;
        AllowsTransparency = true;
        ResizeMode = ResizeMode.NoResize;
        ShowInTaskbar = false;
        Topmost = true;
        ShowActivated = !nonActivating;
        Background = Brushes.Transparent;
        UiHelpers.ApplyStandardTypography(this);
        Foreground = UiHelpers.PrimaryTextBrush(_dark);

        _blurRadius = settings.PreviewGlassBlurRadius;
        _tintOpacity = settings.PreviewGlassTintOpacity;

        _headerPanel = new DockPanel
        {
            Height = 40,
            Margin = new Thickness(14, 0, 14, 0),
            LastChildFill = true
        };

        _contentHost = new Grid();

        _footerText = new TextBlock
        {
            FontSize = 11.5,
            FontWeight = FontWeights.Medium,
            Foreground = UiHelpers.FrozenBrush(_dark ? Color.FromRgb(0x73, 0x73, 0x73) : Color.FromRgb(0xA3, 0xA3, 0xA3)),
            VerticalAlignment = VerticalAlignment.Center
        };
        var footerBar = new Border
        {
            Height = 28,
            Padding = new Thickness(16, 0, 16, 0),
            Child = _footerText
        };

        var cardLayout = new Grid();
        cardLayout.RowDefinitions.Add(new RowDefinition { Height = new GridLength(40) });
        cardLayout.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        cardLayout.RowDefinitions.Add(new RowDefinition { Height = new GridLength(28) });
        Grid.SetRow(_headerPanel, 0);
        Grid.SetRow(_contentHost, 1);
        Grid.SetRow(footerBar, 2);
        cardLayout.Children.Add(_headerPanel);
        cardLayout.Children.Add(_contentHost);
        cardLayout.Children.Add(footerBar);

        var host = new Grid { Margin = new Thickness(ShadowInsetX, ShadowInsetTop, ShadowInsetX, ShadowInsetBottom) };
        var shadow = new System.Windows.Shapes.Path
        {
            Fill = _dark ? Brushes.Black : Brushes.White,
            IsHitTestVisible = false,
            Effect = new DropShadowEffect
            {
                Color = Colors.Black, BlurRadius = 28, ShadowDepth = 8, Direction = 270,
                Opacity = LiquidGlassBackdrop.ShadowOpacity(_dark), RenderingBias = RenderingBias.Quality
            }
        };
        var glass = new Grid { Background = Brushes.Transparent };
        var backdrop = new Canvas { IsHitTestVisible = false };
        RenderOptions.SetBitmapScalingMode(_backdropImage, BitmapScalingMode.Linear);
        backdrop.Children.Add(_backdropImage);
        glass.Children.Add(backdrop);
        glass.Children.Add(_tint);
        glass.Children.Add(cardLayout);
        RenderOptions.SetClearTypeHint(cardLayout, ClearTypeHint.Enabled);

        var rim = new System.Windows.Shapes.Path
        {
            Stroke = LiquidGlassBackdrop.OuterRimBrush(_dark), StrokeThickness = 1.5,
            IsHitTestVisible = false, SnapsToDevicePixels = false
        };
        // 轮廓独立于布局，阴影、玻璃和内描边共享同一条曲线。
        var outline = new Canvas { IsHitTestVisible = false };
        outline.Children.Add(rim);
        glass.Children.Add(outline);
        var shadowLayer = new Canvas { IsHitTestVisible = false };
        shadowLayer.Children.Add(shadow);
        host.Children.Add(shadowLayer);
        host.Children.Add(glass);
        host.SizeChanged += (_, e) =>
        {
            var shape = UiHelpers.ContinuousRect(e.NewSize, CardCornerRadius);
            glass.Clip = shadow.Data = rim.Data = shape;
        };
        Content = host;
        Closed += (_, _) =>
        {
            _loadGeneration++;
            _backdropImage.Source = null;
            _backdropRaw = null;
        };

        SourceInitialized += (_, _) =>
        {
            var hwnd = new WindowInteropHelper(this).Handle;
            if (_nonActivating && hwnd != IntPtr.Zero)
            {
                var ex = Win32Native.GetWindowLong(hwnd, Win32Native.GWL_EXSTYLE)
                    | Win32Native.WS_EX_TOOLWINDOW
                    | Win32Native.WS_EX_NOACTIVATE;
                Win32Native.SetWindowLong(hwnd, Win32Native.GWL_EXSTYLE, ex);
            }
        };

        PreviewKeyDown += OnPreviewKeyDown;
        Deactivated += (_, _) =>
        {
            if (!_nonActivating)
                _ownerDock.HandleOwnedPopupDeactivated(this);
        };
        RenderDetail(detail, resetHtmlToggle: true);
    }

    /// <summary>左右切换时复用当前窗口并跟随选中卡片。</summary>
    public void UpdateDetail(ClipboardCardModel card, ClipboardDetailRow detail, FrameworkElement? anchorElement)
    {
        DataContext = card;
        _detail = detail;
        RenderDetail(detail, resetHtmlToggle: true);
        PositionAboveCard(anchorElement);
    }

    public void PositionAboveCard(FrameworkElement? anchor)
    {
        var dpi = VisualTreeHelper.GetDpi(_ownerDock);
        var monitor = System.Windows.Forms.Screen.FromHandle(new WindowInteropHelper(_ownerDock).Handle).Bounds;
        var screenBounds = new Rect(monitor.Left / dpi.DpiScaleX, monitor.Top / dpi.DpiScaleY,
            monitor.Width / dpi.DpiScaleX, monitor.Height / dpi.DpiScaleY);
        var centerX = anchor is { IsLoaded: true } && PresentationSource.FromVisual(anchor) is not null
            ? anchor.PointToScreen(new Point(anchor.ActualWidth / 2, 0)).X / dpi.DpiScaleX
            : _ownerDock.Left + _ownerDock.Width / 2;
        var dockTop = _ownerDock.Top + DockWindow.ShadowPadTop;
        var bounds = PreviewBounds(PreferredSize(), screenBounds, centerX, dockTop);

        // 先采样再显示。左右切换时只移动底图，避免把上一张预览截入下一张。
        if (!IsVisible)
        {
            var band = PreviewBounds(new System.Windows.Size(680, 600), screenBounds, centerX, dockTop);
            var top = Math.Max(screenBounds.Top, band.Top - 16);
            var bottom = Math.Min(screenBounds.Bottom, band.Bottom + 12);
            _backdropOrigin = new Point(screenBounds.Left, top);
            _backdropImage.Width = screenBounds.Width;
            _backdropImage.Height = bottom - top;
            _backdropRaw = LiquidGlassBackdrop.CaptureRawHalfRes(screenBounds.Left, top, screenBounds.Width,
                bottom - top, dpi.DpiScaleX, dpi.DpiScaleY);
            ApplyGlassAppearance(_blurRadius, _tintOpacity);
        }
        Canvas.SetLeft(_backdropImage, _backdropOrigin.X - bounds.Left);
        Canvas.SetTop(_backdropImage, _backdropOrigin.Y - bounds.Top);
        Width = bounds.Width + ShadowInsetX * 2;
        Height = bounds.Height + ShadowInsetTop + ShadowInsetBottom;
        Left = bounds.Left - ShadowInsetX;
        Top = bounds.Top - ShadowInsetTop;
    }

    internal void ApplyGlassAppearance(int blurRadius, int tintOpacity)
    {
        var allowGlass = _backdropRaw is not null && WindowMaterialService.IsTransparencyAllowed();
        if (!allowGlass)
            _backdropImage.Source = null;
        else if (_backdropImage.Source is null || _blurRadius != blurRadius)
            _backdropImage.Source = LiquidGlassBackdrop.RenderBlurred(_backdropRaw!, blurRadius);

        _blurRadius = blurRadius;
        _tintOpacity = tintOpacity;
        _tint.Background = LiquidGlassBackdrop.TintBrush(_dark, _backdropImage.Source is not null,
            tintOpacityPercent: tintOpacity);
    }

    internal static Rect PreviewBounds(System.Windows.Size preferred, Rect screen, double centerX, double dockTop)
    {
        const double margin = 32, gap = 12;
        var width = Math.Min(preferred.Width, Math.Max(1, screen.Width - margin * 2));
        var available = dockTop - gap - screen.Top - 16;
        var height = Math.Min(preferred.Height, Math.Min(Math.Max(220, available), Math.Max(1, screen.Height - 32)));
        var left = Math.Clamp(centerX - width / 2, screen.Left + margin, Math.Max(screen.Left + margin, screen.Right - margin - width));
        var top = available >= height ? dockTop - gap - height : screen.Top + (screen.Height - height) / 2;
        return new Rect(left, top, width, height);
    }

    private System.Windows.Size PreferredSize()
    {
        if (_detail.IsSensitive && _app.CurrentSettings.RedactSecrets) return new(460, 260);
        if (_detail.Kind == "image")
        {
            if (_card.Width is not > 0 || _card.Height is not > 0) return new(560, 380);
            var w = _card.Width.Value;
            var h = _card.Height.Value;
            var scale = Math.Min(1, Math.Min(648.0 / w, 360.0 / h));
            return new(Math.Clamp(Math.Ceiling(w * scale) + 32, 460, 680),
                       Math.Clamp(Math.Ceiling(h * scale) + 100, 260, 600));
        }
        if (_detail.Kind == "files")
            return new(680, Math.Clamp(84 + ParseFilePaths(_detail.Content).Length * 44, 260, 600));
        if (_detail.SubKind == "color") return new(480, 320);
        if (_detail.SubKind == "url") return new(560, 260);
        return new(680, TextPreviewHeight(_detail.Content));
    }

    // 与 PreviewLayoutHelper 一致，按中西文字符宽度估算换行。超过高度上限就停止扫描。
    internal static double TextPreviewHeight(string text)
    {
        var rows = 0;
        var units = 0.0;
        foreach (var rune in text.EnumerateRunes())
        {
            if (rune.Value == '\n')
            {
                rows += Math.Max(1, (int)Math.Ceiling(units / 36));
                units = 0;
            }
            else if (rune.Value != '\r')
            {
                units += rune.IsAscii ? 0.56 : 1;
            }
            if (rows + units / 36 > 18) return 600;
        }
        rows += Math.Max(1, (int)Math.Ceiling(units / 36));
        return Math.Clamp(92 + rows * 28, 260, 600);
    }

    private void RenderDetail(ClipboardDetailRow detail, bool resetHtmlToggle)
    {
        _loadGeneration++;
        if (resetHtmlToggle)
        {
            _renderHtml = false;
            _copiedFeedback = false;
        }

        RebuildHeader(detail);
        RebuildBody(detail);
        _footerText.Text = BuildFooterMeta(detail);
    }

    private void RebuildHeader(ClipboardDetailRow detail)
    {
        _headerPanel.Children.Clear();
        var redacted = detail.IsSensitive && _app.CurrentSettings.RedactSecrets;

        // 左侧：关闭 X + 类型标题 + 备注胶囊
        var leftCluster = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };

        var closeBtn = new Button
        {
            Width = 20,
            Height = 20,
            Margin = new Thickness(0, 0, 8, 0),
            Background = Brushes.Transparent,
            BorderThickness = new Thickness(0),
            Cursor = Cursors.Hand,
            ToolTip = "关闭预览 (Esc)",
            Content = new LucideIcon
            {
                Glyph = "X",
                Size = 11,
                StrokeThickness = 2.2,
                IconBrush = UiHelpers.FrozenBrush(_dark ? Color.FromRgb(0xD4, 0xD4, 0xD4) : Color.FromRgb(0x52, 0x52, 0x52))
            },
            Template = BuildHoverPillTemplate(11, _dark ? Color.FromArgb(0x18, 0xFF, 0xFF, 0xFF) : Color.FromArgb(0x12, 0x00, 0x00, 0x00))
        };
        closeBtn.Click += (_, _) => Close();
        leftCluster.Children.Add(closeBtn);

        leftCluster.Children.Add(new TextBlock
        {
            Text = FormatTypeLabel(detail),
            FontSize = 13.5,
            FontWeight = FontWeights.Bold,
            VerticalAlignment = VerticalAlignment.Center,
            Foreground = UiHelpers.FrozenBrush(_dark ? Color.FromRgb(0xF5, 0xF5, 0xF5) : Color.FromRgb(0x26, 0x26, 0x26))
        });

        if (!string.IsNullOrWhiteSpace(detail.Note))
        {
            leftCluster.Children.Add(new Border
            {
                CornerRadius = new CornerRadius(6),
                Background = UiHelpers.FrozenBrush(_dark ? Color.FromArgb(0x14, 255, 255, 255) : Color.FromArgb(0x0A, 0, 0, 0)),
                Padding = new Thickness(8, 3, 8, 3),
                Margin = new Thickness(8, 0, 0, 0),
                VerticalAlignment = VerticalAlignment.Center,
                Child = new TextBlock
                {
                    Text = detail.Note,
                    FontSize = 11.5,
                    FontWeight = FontWeights.Medium,
                    MaxWidth = 200,
                    TextTrimming = TextTrimming.CharacterEllipsis,
                    Foreground = UiHelpers.SecondaryTextBrush(_dark)
                }
            });
        }

        // 右侧：HTML 视图切换 + 来源应用图标 + 复制胶囊按钮
        var rightCluster = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };

        if (!redacted && detail.Kind == "text" && detail.SubKind == "html" && !string.IsNullOrWhiteSpace(detail.RichContent))
        {
            var htmlBtn = new Button
            {
                Margin = new Thickness(0, 0, 8, 0),
                Padding = new Thickness(8, 3, 8, 3),
                Background = UiHelpers.FrozenBrush(_dark ? Color.FromArgb(0x18, 0xFF, 0xFF, 0xFF) : Color.FromArgb(0x0D, 0x00, 0x00, 0x00)),
                BorderThickness = new Thickness(0),
                Cursor = Cursors.Hand,
                Content = new TextBlock
                {
                    Text = _renderHtml ? "纯文本" : "HTML 视图",
                    FontSize = 11.5,
                    FontWeight = FontWeights.Medium,
                    Foreground = UiHelpers.FrozenBrush(_dark ? Color.FromRgb(0xD4, 0xD4, 0xD4) : Color.FromRgb(0x52, 0x52, 0x52))
                },
                Template = BuildHoverPillTemplate(6, _dark ? Color.FromArgb(0x28, 0xFF, 0xFF, 0xFF) : Color.FromArgb(0x1A, 0x00, 0x00, 0x00))
            };
            htmlBtn.Click += (_, _) =>
            {
                _renderHtml = !_renderHtml;
                RebuildHeader(_detail);
                RebuildBody(_detail);
            };
            rightCluster.Children.Add(htmlBtn);
        }

        // 来源应用图标（20×20）
        rightCluster.Children.Add(BuildSourceIconBadge(detail));

        // 复制按钮（带 1s 绿色已复制反馈）
        if (!string.Equals(detail.RemoteFileState, "available", StringComparison.OrdinalIgnoreCase))
        {
            var copyRow = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            var copyFg = _copiedFeedback
                ? UiHelpers.FrozenBrush(Color.FromRgb(0x16, 0xA3, 0x4A))
                : UiHelpers.FrozenBrush(_dark ? Color.FromRgb(0xE5, 0xE5, 0xE5) : Color.FromRgb(0x40, 0x40, 0x40));
            copyRow.Children.Add(new LucideIcon
            {
                Glyph = _copiedFeedback ? "CircleCheck" : "Copy",
                Size = 12,
                StrokeThickness = 2.0,
                IconBrush = copyFg,
                Margin = new Thickness(0, 0, 4, 0)
            });
            copyRow.Children.Add(new TextBlock
            {
                Text = _copiedFeedback ? "已复制" : "复制",
                FontSize = 12,
                FontWeight = FontWeights.Medium,
                Foreground = copyFg,
                VerticalAlignment = VerticalAlignment.Center
            });

            var copyBtn = new Button
            {
                Margin = new Thickness(8, 0, 0, 0),
                Padding = new Thickness(10, 4, 10, 4),
                Background = _copiedFeedback
                    ? UiHelpers.FrozenBrush(Color.FromArgb(0x24, 0x22, 0xC5, 0x5E))
                    : UiHelpers.FrozenBrush(_dark ? Color.FromArgb(0x18, 0xFF, 0xFF, 0xFF) : Color.FromArgb(0x0D, 0x00, 0x00, 0x00)),
                BorderThickness = new Thickness(0),
                Cursor = Cursors.Hand,
                Content = copyRow,
                Template = BuildHoverPillTemplate(6, _dark ? Color.FromArgb(0x28, 0xFF, 0xFF, 0xFF) : Color.FromArgb(0x1A, 0x00, 0x00, 0x00))
            };
            copyBtn.Click += async (_, _) =>
            {
                try
                {
                    await _onCopy(_detail);
                    _copiedFeedback = true;
                    RebuildHeader(_detail);
                    var gen = _loadGeneration;
                    var timer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(1.1) };
                    timer.Tick += (_, _) =>
                    {
                        timer.Stop();
                        if (_loadGeneration == gen && IsVisible)
                        {
                            _copiedFeedback = false;
                            RebuildHeader(_detail);
                        }
                    };
                    timer.Start();
                }
                catch { }
            };
            rightCluster.Children.Add(copyBtn);
        }

        DockPanel.SetDock(rightCluster, Dock.Right);
        _headerPanel.Children.Add(rightCluster);
        _headerPanel.Children.Add(leftCluster);
    }

    private UIElement BuildSourceIconBadge(ClipboardDetailRow detail)
    {
        var holder = new Border
        {
            Width = 20,
            Height = 20,
            CornerRadius = new CornerRadius(4.5),
            ClipToBounds = true,
            VerticalAlignment = VerticalAlignment.Center
        };

        var fallbackBrush = UiHelpers.FrozenBrush(Color.FromRgb(0x3B, 0x82, 0xF6));
        holder.Background = UiHelpers.FrozenBrush(Color.FromArgb(0x24, 0x3B, 0x82, 0xF6));
        holder.Child = new LucideIcon
        {
            Glyph = detail.Kind switch
            {
                "image" => "Image",
                "files" => "Folder",
                _ => detail.SubKind switch
                {
                    "url" => "Link",
                    "color" => "Palette",
                    "html" or "rtf" => "Code",
                    _ => "FileText"
                }
            },
            Size = 11,
            StrokeThickness = 2.0,
            IconBrush = fallbackBrush
        };

        // 预览和卡片观察同一份图标，文件晚到时一起替换占位符。
        var badge = new Grid { Width = 20, Height = 20 };
        badge.SetBinding(ToolTipProperty, nameof(ClipboardCardModel.SourceAppLabel));
        holder.SetBinding(VisibilityProperty, nameof(ClipboardCardModel.FallbackIconVisibility));
        var icon = new Image { Stretch = Stretch.Uniform };
        icon.SetBinding(Image.SourceProperty, nameof(ClipboardCardModel.SourceAppIcon));
        RenderOptions.SetBitmapScalingMode(icon, BitmapScalingMode.HighQuality);
        badge.Children.Add(holder);
        badge.Children.Add(icon);
        return badge;
    }

    private void RebuildBody(ClipboardDetailRow detail)
    {
        _contentHost.Children.Clear();
        var redacted = detail.IsSensitive && _app.CurrentSettings.RedactSecrets;

        if (redacted)
        {
            var stack = new StackPanel
            {
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center
            };
            stack.Children.Add(new LucideIcon
            {
                Glyph = "ShieldAlert",
                Size = 30,
                StrokeThickness = 1.8,
                IconBrush = UiHelpers.FrozenBrush(Color.FromRgb(0x9C, 0xA3, 0xAF)),
                HorizontalAlignment = HorizontalAlignment.Center,
                Margin = new Thickness(0, 0, 0, 10)
            });
            stack.Children.Add(new TextBlock
            {
                Text = "••••••••••••••••（敏感内容已按隐私设置脱敏）",
                FontFamily = new FontFamily("Consolas"),
                FontSize = 13,
                Opacity = 0.68,
                HorizontalAlignment = HorizontalAlignment.Center
            });
            _contentHost.Children.Add(stack);
            return;
        }

        if (detail.SubKind == "color")
        {
            var raw = detail.Content.Trim();
            var panel = new Grid { Margin = new Thickness(20, 12, 20, 12) };
            panel.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
            panel.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

            var swatchBrush = CssSwatchParser.TryParseBrush(raw)
                ?? UiHelpers.FrozenBrush(Color.FromRgb(0x9C, 0xA3, 0xAF));
            var swatchBorder = new Border
            {
                CornerRadius = new CornerRadius(14),
                Background = swatchBrush,
                BorderBrush = UiHelpers.FrozenBrush(_dark ? Color.FromArgb(0x22, 0xFF, 0xFF, 0xFF) : Color.FromArgb(0x1C, 0x00, 0x00, 0x00)),
                BorderThickness = new Thickness(1),
                MaxHeight = 180
            };
            Grid.SetRow(swatchBorder, 0);
            panel.Children.Add(swatchBorder);

            var hexBox = CreateSelectableTextBox(raw, fontSize: 14, bold: true, mono: true);
            hexBox.HorizontalAlignment = HorizontalAlignment.Center;
            hexBox.Margin = new Thickness(0, 12, 0, 0);
            Grid.SetRow(hexBox, 1);
            panel.Children.Add(hexBox);

            _contentHost.Children.Add(panel);
            return;
        }

        if (detail.SubKind == "url")
        {
            var rawUrl = detail.Content.Trim();
            var normUrl = rawUrl.StartsWith("http://", StringComparison.OrdinalIgnoreCase)
                          || rawUrl.StartsWith("https://", StringComparison.OrdinalIgnoreCase)
                ? rawUrl
                : $"https://{rawUrl}";
            string host = "网页链接";
            if (Uri.TryCreate(normUrl, UriKind.Absolute, out var uri) && !string.IsNullOrWhiteSpace(uri.Host))
                host = uri.Host.StartsWith("www.", StringComparison.OrdinalIgnoreCase) ? uri.Host[4..] : uri.Host;

            var stack = new StackPanel { Margin = new Thickness(24, 16, 24, 16) };
            stack.Children.Add(new TextBlock
            {
                Text = host,
                FontSize = 16,
                FontWeight = FontWeights.SemiBold,
                Margin = new Thickness(0, 0, 0, 10)
            });

            var urlBox = new Border
            {
                CornerRadius = new CornerRadius(10),
                Background = UiHelpers.FrozenBrush(_dark ? Color.FromArgb(0x10, 0xFF, 0xFF, 0xFF) : Color.FromArgb(0x09, 0x00, 0x00, 0x00)),
                BorderBrush = UiHelpers.FrozenBrush(_dark ? Color.FromArgb(0x1C, 0xFF, 0xFF, 0xFF) : Color.FromArgb(0x14, 0x00, 0x00, 0x00)),
                BorderThickness = new Thickness(0.75),
                Padding = new Thickness(14, 11, 14, 11),
                Margin = new Thickness(0, 0, 0, 12)
            };
            var urlRow = new DockPanel();
            var iconBadge = new Border
            {
                Width = 28,
                Height = 28,
                CornerRadius = new CornerRadius(8),
                Background = UiHelpers.FrozenBrush(_dark ? Color.FromRgb(0x26, 0x26, 0x26) : Color.FromRgb(0xFF, 0xFF, 0xFF)),
                Margin = new Thickness(0, 0, 12, 0),
                VerticalAlignment = VerticalAlignment.Top,
                Child = new LucideIcon { Glyph = "Link", Size = 14, StrokeThickness = 2.0, IconBrush = UiHelpers.FrozenBrush(Color.FromRgb(0x16, 0x77, 0xFF)) }
            };
            DockPanel.SetDock(iconBadge, Dock.Left);
            urlRow.Children.Add(iconBadge);
            urlRow.Children.Add(CreateSelectableTextBox(rawUrl, fontSize: 13, bold: false, mono: true));
            urlBox.Child = urlRow;
            stack.Children.Add(urlBox);

            var openBtn = new Button
            {
                Content = "在浏览器中打开",
                HorizontalAlignment = HorizontalAlignment.Left,
                Padding = new Thickness(12, 5, 12, 5),
                FontSize = 12,
                FontWeight = FontWeights.Medium,
                Foreground = Brushes.White,
                Background = UiHelpers.FrozenBrush(Color.FromRgb(0x00, 0x7A, 0xFF)),
                BorderThickness = new Thickness(0),
                Cursor = Cursors.Hand,
                Template = BuildHoverPillTemplate(7, Color.FromRgb(0x00, 0x62, 0xCC))
            };
            openBtn.Click += (_, _) =>
            {
                try { Process.Start(new ProcessStartInfo(normUrl) { UseShellExecute = true }); } catch { }
            };
            stack.Children.Add(openBtn);

            _contentHost.Children.Add(new ScrollViewer
            {
                VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
                Content = stack
            });
            return;
        }

        if (detail.Kind == "image")
        {
            var bg = new Border { Background = CreateDotGridBrush(_dark) };
            var imgHost = new Grid { Margin = new Thickness(16) };
            var fullPath = _app.ResolveDataPath(detail.Content);
            var loading = new TextBlock
            {
                Text = File.Exists(fullPath) ? "正在加载高清预览…" : "远端图片尚未下载到本地",
                FontSize = 12.5,
                Opacity = 0.65,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center
            };
            imgHost.Children.Add(loading);
            bg.Child = imgHost;
            _contentHost.Children.Add(bg);

            if (File.Exists(fullPath))
            {
                var gen = _loadGeneration;
                _ = BitmapMemoryCache.LoadAsync(fullPath, decodePixelWidth: 1200).ContinueWith(t =>
                {
                    if (t.Status != TaskStatus.RanToCompletion || t.Result is null) return;
                    var bmp = t.Result;
                    Dispatcher.BeginInvoke(() =>
                    {
                        if (_loadGeneration != gen) return;
                        imgHost.Children.Clear();
                        var image = new Image
                        {
                            Source = bmp,
                            MaxWidth = _card.Width is > 0 ? _card.Width.Value : bmp.PixelWidth,
                            MaxHeight = Math.Min(360, _card.Height is > 0 ? _card.Height.Value : bmp.PixelHeight),
                            Stretch = Stretch.Uniform,
                            HorizontalAlignment = HorizontalAlignment.Center,
                            VerticalAlignment = VerticalAlignment.Center
                        };
                        RenderOptions.SetBitmapScalingMode(image, BitmapScalingMode.HighQuality);
                        image.SizeChanged += (_, e) => image.Clip = UiHelpers.ContinuousRect(e.NewSize, 8);
                        imgHost.Children.Add(new Grid
                        {
                            Effect = new DropShadowEffect { BlurRadius = 16, ShadowDepth = 3, Direction = 270, Opacity = 0.14 },
                            Children = { image }
                        });
                    });
                }, TaskScheduler.Default);
            }
            return;
        }

        if (detail.Kind == "files")
        {
            var paths = ParseFilePaths(detail.Content);
            var isRemoteUnready = string.Equals(detail.RemoteFileState, "available", StringComparison.OrdinalIgnoreCase);
            var stack = new StackPanel { Margin = new Thickness(8) };
            var gen = _loadGeneration;

            foreach (var rawPath in paths)
            {
                var isDir = Directory.Exists(rawPath);
                var exists = isDir || File.Exists(rawPath);
                var missing = !exists && !isRemoteUnready;
                var name = Path.GetFileName(rawPath.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar));
                if (string.IsNullOrWhiteSpace(name)) name = rawPath;

                var rowGrid = new DockPanel { LastChildFill = true };
                var icon = ShellFileIconCache.GetIcon(rawPath, isDir);
                var iconView = icon is not null
                    ? (UIElement)new System.Windows.Controls.Image { Source = icon, Width = 24, Height = 24, Margin = new Thickness(0, 0, 10, 0), VerticalAlignment = VerticalAlignment.Center }
                    : new LucideIcon { Glyph = isDir ? "Folder" : "File", Size = 18, Margin = new Thickness(3, 0, 13, 0), IconBrush = UiHelpers.FrozenBrush(Color.FromRgb(0x6B, 0x72, 0x80)) };
                DockPanel.SetDock(iconView, Dock.Left);
                rowGrid.Children.Add(iconView);

                var sizeLabel = new TextBlock
                {
                    Text = isDir ? "文件夹" : "文件",
                    FontFamily = new FontFamily("Consolas"),
                    FontSize = 12,
                    Foreground = UiHelpers.FrozenBrush(Color.FromRgb(0xA3, 0xA3, 0xA3)),
                    VerticalAlignment = VerticalAlignment.Center,
                    Margin = new Thickness(10, 0, 0, 0)
                };
                DockPanel.SetDock(sizeLabel, Dock.Right);
                rowGrid.Children.Add(sizeLabel);

                var textCol = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
                var nameTb = new TextBlock
                {
                    Text = name,
                    FontSize = 12,
                    FontWeight = FontWeights.Medium,
                    TextTrimming = TextTrimming.CharacterEllipsis
                };
                if (missing) nameTb.TextDecorations = System.Windows.TextDecorations.Strikethrough;
                textCol.Children.Add(nameTb);
                textCol.Children.Add(new TextBlock
                {
                    Text = isRemoteUnready ? "远端文件（未下载）" : (exists ? rawPath : "原文件已移动或删除"),
                    FontSize = 11,
                    Foreground = UiHelpers.FrozenBrush(Color.FromRgb(0xA3, 0xA3, 0xA3)),
                    TextTrimming = TextTrimming.CharacterEllipsis
                });
                rowGrid.Children.Add(textCol);

                var rowCard = new Border
                {
                    CornerRadius = new CornerRadius(8),
                    MinHeight = 42,
                    Padding = new Thickness(12, 6, 12, 6),
                    Margin = new Thickness(0, 1, 0, 1),
                    Opacity = missing ? 0.5 : 1.0,
                    ToolTip = isRemoteUnready ? name : rawPath,
                    Child = rowGrid
                };
                stack.Children.Add(rowCard);

                if (!isDir && exists)
                {
                    var capturedPath = rawPath;
                    _ = Task.Run(() =>
                    {
                        try { return new FileInfo(capturedPath).Length; } catch { return -1L; }
                    }).ContinueWith(t =>
                    {
                        if (t.Status != TaskStatus.RanToCompletion || t.Result < 0) return;
                        var formatted = FormatBytes(t.Result);
                        Dispatcher.BeginInvoke(() =>
                        {
                            if (_loadGeneration == gen) sizeLabel.Text = formatted;
                        });
                    }, TaskScheduler.Default);
                }
            }

            _contentHost.Children.Add(new ScrollViewer
            {
                VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
                Content = stack
            });
            return;
        }

        if (_renderHtml && detail.SubKind == "html" && !string.IsNullOrWhiteSpace(detail.RichContent))
        {
            var doc = BuildLightweightHtmlDocument(detail.RichContent, _dark);
            var viewer = new FlowDocumentScrollViewer
            {
                Document = doc,
                VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
                Background = Brushes.Transparent,
                IsToolBarVisible = false,
                Padding = new Thickness(16, 6, 16, 6)
            };
            _contentHost.Children.Add(viewer);
            return;
        }

        // 普通文本 / 代码：无边框可选中只读文本框（完美支持拖选与 Ctrl+C）
        var text = detail.Content.Length > 60_000 ? detail.Content[..60_000] + "\n…（文本过长，已截断预览）" : detail.Content;
        var textBox = CreateSelectableTextBox(text, fontSize: 16.5, bold: false, mono: false);
        textBox.Padding = new Thickness(22, 16, 22, 12);
        TextBlock.SetLineHeight(textBox, 28);
        textBox.VerticalScrollBarVisibility = ScrollBarVisibility.Auto;
        textBox.AcceptsReturn = true;
        _contentHost.Children.Add(textBox);
    }

    private TextBox CreateSelectableTextBox(string text, double fontSize, bool bold, bool mono)
    {
        var tb = new TextBox
        {
            Text = text,
            IsReadOnly = true,
            IsReadOnlyCaretVisible = false,
            BorderThickness = new Thickness(0),
            Background = Brushes.Transparent,
            Foreground = Foreground,
            FontSize = fontSize,
            FontWeight = bold ? FontWeights.Bold : FontWeights.Normal,
            TextWrapping = TextWrapping.Wrap,
            SelectionBrush = UiHelpers.FrozenBrush(Color.FromArgb(0x55, 0x00, 0x7A, 0xFF)),
            FocusVisualStyle = null
        };
        if (mono) tb.FontFamily = new FontFamily("Consolas");
        TextBlock.SetLineHeight(tb, fontSize * 1.55);
        return tb;
    }

    private void OnPreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key is Key.Escape or Key.Space)
        {
            e.Handled = true;
            if (!e.IsRepeat) Close();
        }
        else if (e.Key is Key.Left or Key.Right)
        {
            _ownerDock.StepPreviewSelection(e.Key == Key.Right ? 1 : -1);
            e.Handled = true;
        }
    }

    private string BuildFooterMeta(ClipboardDetailRow detail)
    {
        if (detail.IsSensitive && _app.CurrentSettings.RedactSecrets)
            return "敏感内容已按隐私设置脱敏";
        return detail.Kind switch
        {
            "image" => _card.Width is > 0 && _card.Height is > 0
                ? $"{_card.Width.Value} × {_card.Height.Value} 像素"
                : "图片",
            "files" => $"{ParseFilePaths(detail.Content).Length} 个项目",
            _ => $"{detail.Content.Length} 字符 · {detail.Content.Split('\n').Length} 行"
        };
    }

    private static string FormatTypeLabel(ClipboardDetailRow detail) => detail.Kind switch
    {
        "image" => "图片",
        "files" => "文件",
        _ => detail.SubKind switch
        {
            "url" => "链接",
            "color" => "颜色",
            "html" => "HTML 富文本",
            "rtf" => "RTF 富文本",
            "email" => "邮箱",
            _ => "纯文本"
        }
    };

    private static string[] ParseFilePaths(string json)
    {
        try { return JsonSerializer.Deserialize<string[]>(json) ?? []; }
        catch { return string.IsNullOrWhiteSpace(json) ? [] : [json]; }
    }

    private static string FormatBytes(long bytes) => bytes switch
    {
        >= 1024 * 1024 * 1024 => $"{bytes / 1073741824.0:F2} GB",
        >= 1024 * 1024 => $"{bytes / 1048576.0:F1} MB",
        >= 1024 => $"{bytes / 1024.0:F1} KB",
        _ => $"{bytes} B"
    };

    private static Brush CreateDotGridBrush(bool dark)
    {
        var group = new DrawingGroup();
        group.Children.Add(new GeometryDrawing(
            UiHelpers.FrozenBrush(dark ? Color.FromArgb(0x1A, 255, 255, 255) : Color.FromArgb(0x14, 0, 0, 0)),
            null,
            new EllipseGeometry(new Point(5, 5), 0.8, 0.8)));

        var brush = new DrawingBrush(group)
        {
            TileMode = TileMode.Tile,
            Viewport = new Rect(0, 0, 10, 10),
            Viewbox = new Rect(0, 0, 10, 10),
            ViewboxUnits = BrushMappingMode.Absolute,
            ViewportUnits = BrushMappingMode.Absolute
        };
        brush.Freeze();
        return brush;
    }

    private static FlowDocument BuildLightweightHtmlDocument(string html, bool dark)
    {
        var doc = new FlowDocument
        {
            FontFamily = UiHelpers.UiFontFamily,
            FontSize = 14,
            LineHeight = 22,
            Foreground = UiHelpers.FrozenBrush(dark ? Color.FromRgb(0xF5, 0xF5, 0xF5) : Color.FromRgb(0x17, 0x17, 0x17)),
            PagePadding = new Thickness(6)
        };

        // 移除 <style>/<script> 块，将常见块级标签拆段，再解码 HTML 实体
        var cleaned = Regex.Replace(html, @"<(script|style)\b[^>]*>[\s\S]*?</\1>", "", RegexOptions.IgnoreCase);
        cleaned = Regex.Replace(cleaned, @"<\s*br\s*/?>", "\n", RegexOptions.IgnoreCase);
        cleaned = Regex.Replace(cleaned, @"</\s*(p|div|li|tr|h[1-6])\s*>", "\n", RegexOptions.IgnoreCase);
        cleaned = Regex.Replace(cleaned, @"<\s*li\b[^>]*>", "• ", RegexOptions.IgnoreCase);
        cleaned = Regex.Replace(cleaned, @"<[^>]+>", "");
        cleaned = WebUtility.HtmlDecode(cleaned);

        foreach (var rawLine in cleaned.Split('\n'))
        {
            var line = rawLine.Trim();
            if (line.Length == 0) continue;
            doc.Blocks.Add(new Paragraph(new Run(line)) { Margin = new Thickness(0, 0, 0, 6) });
        }
        if (doc.Blocks.Count == 0)
            doc.Blocks.Add(new Paragraph(new Run("（空 HTML 内容）")));
        return doc;
    }

    private static ControlTemplate BuildHoverPillTemplate(double radius, Color hoverBg)
    {
        var border = new FrameworkElementFactory(typeof(Border));
        border.Name = "PillBg";
        border.SetValue(Border.CornerRadiusProperty, new CornerRadius(radius));
        border.SetBinding(Border.BackgroundProperty, new System.Windows.Data.Binding("Background")
        {
            RelativeSource = new System.Windows.Data.RelativeSource(System.Windows.Data.RelativeSourceMode.TemplatedParent)
        });
        border.SetBinding(Border.PaddingProperty, new System.Windows.Data.Binding("Padding")
        {
            RelativeSource = new System.Windows.Data.RelativeSource(System.Windows.Data.RelativeSourceMode.TemplatedParent)
        });
        var presenter = new FrameworkElementFactory(typeof(ContentPresenter));
        presenter.SetValue(ContentPresenter.HorizontalAlignmentProperty, HorizontalAlignment.Center);
        presenter.SetValue(ContentPresenter.VerticalAlignmentProperty, VerticalAlignment.Center);
        border.AppendChild(presenter);

        var trigger = new Trigger { Property = UIElement.IsMouseOverProperty, Value = true };
        trigger.Setters.Add(new Setter(Border.BackgroundProperty, UiHelpers.FrozenBrush(hoverBg), "PillBg"));

        var tpl = new ControlTemplate(typeof(Button)) { VisualTree = border };
        tpl.Triggers.Add(trigger);
        return tpl;
    }
}
