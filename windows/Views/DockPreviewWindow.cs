using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Net;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Effects;
using System.Windows.Shapes;
using System.Windows.Threading;
using Brush = System.Windows.Media.Brush;
using Color = System.Windows.Media.Color;
using Cursors = System.Windows.Input.Cursors;
using Path = System.IO.Path;
using Point = System.Windows.Point;
using PurePaste.Platform;
using PurePaste.Storage;

namespace PurePaste.Views;

/// <summary>
/// 1:1 对齐 macOS PreviewSheet 的统一带底部箭头预览浮窗：
/// - 同时承载「悬停预览（不抢焦点）」与「空格/右键详情预览（可交互、可滚动、支持左右键跟随切换）」；
/// - 采用单层 AllowsTransparency 透明容器（主体为实色 22px 圆角卡片 + 底部 14×14 菱形箭头 + 柔和阴影），
///   无需双 HWND，在 Win10 / Win11 下均零黑边、零裁切。
/// </summary>
public sealed class DockPreviewWindow : Window
{
    private const double ShadowInsetX = 22;
    private const double ShadowInsetTop = 14;
    private const double ShadowInsetBottom = 26;
    private const double CardCornerRadius = 22;

    private readonly App _app;
    private readonly DockWindow _ownerDock;
    private readonly Func<ClipboardDetailRow, Task> _onCopy;
    private readonly bool _nonActivating;
    private readonly Canvas _stage;
    private readonly Grid _cardShadowHost;
    private readonly Border _shadowCardShape;
    private readonly Border _shadowArrowShape;
    private readonly Grid _cardFrame;
    private readonly Border _cardBody;
    private readonly Border _arrowDiamond;
    private readonly DockPanel _headerPanel;
    private readonly Grid _contentHost;
    private readonly TextBlock _footerText;
    private readonly bool _dark;

    private ClipboardCardRow _card;
    private ClipboardDetailRow _detail;
    private bool _renderHtml;
    private bool _copiedFeedback;
    private double _cardWidth = 640;
    private double _cardHeight = 280;
    private IntPtr _hwnd;
    private int _loadGeneration;

    public string CurrentItemId => _detail.Id;
    public bool IsInteractive => !_nonActivating;

    public DockPreviewWindow(
        App app,
        DockWindow ownerDock,
        ClipboardCardRow card,
        ClipboardDetailRow detail,
        Func<ClipboardDetailRow, Task> onCopy,
        bool nonActivating)
    {
        _app = app;
        _ownerDock = ownerDock;
        _card = card;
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
        UseLayoutRounding = true;
        SnapsToDevicePixels = true;
        TextOptions.SetTextFormattingMode(this, TextFormattingMode.Display);
        TextOptions.SetTextRenderingMode(this, TextRenderingMode.Auto);
        FontFamily = new FontFamily("Segoe UI Variable Text, Segoe UI, Microsoft YaHei UI");
        Foreground = UiHelpers.FrozenBrush(_dark ? Color.FromRgb(0xF5, 0xF5, 0xF5) : Color.FromRgb(0x17, 0x17, 0x17));

        var surfaceBrush = UiHelpers.FrozenBrush(_dark ? Color.FromRgb(0x1E, 0x1E, 0x1E) : Color.FromRgb(0xFF, 0xFF, 0xFF));
        var borderBrush = UiHelpers.FrozenBrush(_dark ? Color.FromArgb(0x26, 0xFF, 0xFF, 0xFF) : Color.FromArgb(0x1A, 0x00, 0x00, 0x00));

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

        _cardBody = new Border
        {
            CornerRadius = new CornerRadius(CardCornerRadius),
            Background = surfaceBrush,
            BorderBrush = borderBrush,
            BorderThickness = new Thickness(0.75),
            ClipToBounds = true,
            Child = cardLayout
        };

        // 底部指向选中卡片中心的 14×14 菱形箭头（与主体卡片共享同一阴影容器，无缝融合）
        _arrowDiamond = new Border
        {
            Width = 14,
            Height = 14,
            CornerRadius = new CornerRadius(2),
            Background = surfaceBrush,
            BorderBrush = borderBrush,
            BorderThickness = new Thickness(0, 0, 0.75, 0.75),
            IsHitTestVisible = false,
            RenderTransformOrigin = new Point(0.5, 0.5),
            RenderTransform = new RotateTransform(45)
        };

        _cardFrame = new Grid();
        _cardFrame.Children.Add(_cardBody);

        // 独立底层阴影兄弟层（卡片矩形 + 14×14 箭头同步投射统一阴影，正文层零 Effect 不发糊）
        _shadowCardShape = new Border
        {
            CornerRadius = new CornerRadius(CardCornerRadius),
            Background = surfaceBrush,
            IsHitTestVisible = false
        };
        _shadowArrowShape = new Border
        {
            Width = 14,
            Height = 14,
            CornerRadius = new CornerRadius(2),
            Background = surfaceBrush,
            IsHitTestVisible = false,
            RenderTransformOrigin = new Point(0.5, 0.5),
            RenderTransform = new RotateTransform(45)
        };
        var shadowCanvas = new Canvas
        {
            IsHitTestVisible = false,
            Effect = new DropShadowEffect
            {
                Color = Colors.Black,
                BlurRadius = 26,
                ShadowDepth = 8,
                Direction = 270,
                Opacity = _dark ? 0.52 : 0.20,
                RenderingBias = RenderingBias.Quality
            }
        };
        shadowCanvas.Children.Add(_shadowCardShape);
        shadowCanvas.Children.Add(_shadowArrowShape);

        var compositeCanvas = new Canvas();
        compositeCanvas.Children.Add(_cardFrame);
        compositeCanvas.Children.Add(_arrowDiamond);
        System.Windows.Controls.Panel.SetZIndex(_cardFrame, 1);
        System.Windows.Controls.Panel.SetZIndex(_arrowDiamond, 2);

        _cardShadowHost = new Grid { Background = Brushes.Transparent };
        _cardShadowHost.Children.Add(shadowCanvas);
        _cardShadowHost.Children.Add(compositeCanvas);

        _stage = new Canvas { Background = Brushes.Transparent };
        Canvas.SetLeft(_cardShadowHost, ShadowInsetX);
        Canvas.SetTop(_cardShadowHost, ShadowInsetTop);
        _stage.Children.Add(_cardShadowHost);
        Content = _stage;

        SourceInitialized += (_, _) =>
        {
            _hwnd = new WindowInteropHelper(this).Handle;
            if (_nonActivating && _hwnd != IntPtr.Zero)
            {
                var ex = Win32Native.GetWindowLong(_hwnd, Win32Native.GWL_EXSTYLE)
                    | Win32Native.WS_EX_TOOLWINDOW
                    | Win32Native.WS_EX_NOACTIVATE;
                Win32Native.SetWindowLong(_hwnd, Win32Native.GWL_EXSTYLE, ex);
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

    public bool ContainsScreenPoint(int x, int y)
    {
        var h = _hwnd != IntPtr.Zero ? _hwnd : new WindowInteropHelper(this).Handle;
        return h != IntPtr.Zero && Win32Native.GetWindowRect(h, out var rect) && rect.Contains(x, y);
    }

    /// <summary>原地更新预览内容并重定位箭头（供左右方向键平滑切换卡片时调用，零闪屏）。</summary>
    public void UpdateDetail(ClipboardCardRow card, ClipboardDetailRow detail, FrameworkElement? anchorElement, Rect screenBounds)
    {
        _card = card;
        _detail = detail;
        RenderDetail(detail, resetHtmlToggle: true);
        PositionAboveCard(anchorElement, screenBounds);
    }

    /// <summary>锚定到指定卡片正上方，并将底部菱形箭头精确对准卡片中心。</summary>
    public void PositionAboveCard(FrameworkElement? anchor, Rect screenBounds, double gap = 10)
    {
        var maxCardW = Math.Max(360, Math.Min(680, screenBounds.Width - 48));
        var maxCardH = Math.Max(200, Math.Min(420, _ownerDock.Top - screenBounds.Top - gap - 20));
        ComputePreferredSize(maxCardW, maxCardH, out _cardWidth, out _cardHeight);

        _cardFrame.Width = _cardWidth;
        _cardFrame.Height = _cardHeight;
        _shadowCardShape.Width = _cardWidth;
        _shadowCardShape.Height = _cardHeight;
        _cardShadowHost.Width = _cardWidth;
        _cardShadowHost.Height = _cardHeight + 8;

        Width = _cardWidth + ShadowInsetX * 2;
        Height = _cardHeight + ShadowInsetTop + ShadowInsetBottom;
        _stage.Width = Width;
        _stage.Height = Height;

        double anchorCenterX;
        double anchorTop;
        if (anchor is not null && anchor.IsLoaded && PresentationSource.FromVisual(anchor) is not null)
        {
            var dpi = VisualTreeHelper.GetDpi(anchor);
            var sx = dpi.DpiScaleX > 0 ? dpi.DpiScaleX : 1.0;
            var sy = dpi.DpiScaleY > 0 ? dpi.DpiScaleY : 1.0;
            var screenPt = anchor.PointToScreen(new Point(0, 0));
            anchorCenterX = screenPt.X / sx + anchor.ActualWidth / 2.0;
            anchorTop = Math.Min(screenPt.Y / sy, _ownerDock.Top);
        }
        else
        {
            anchorCenterX = _ownerDock.Left + _ownerDock.Width / 2.0;
            anchorTop = _ownerDock.Top;
        }

        // 卡片本体左边界贴屏幕安全区，窗口整体偏移扣除左侧阴影留白
        var cardLeft = Math.Clamp(anchorCenterX - _cardWidth / 2.0, screenBounds.Left + 16, screenBounds.Right - _cardWidth - 16);
        var cardTop = Math.Max(screenBounds.Top + 14, anchorTop - _cardHeight - gap);

        Left = cardLeft - ShadowInsetX;
        Top = cardTop - ShadowInsetTop;

        // 底部菱形箭头跟随锚点中心（限制在圆角安全区内，避免探出 22px 圆角）
        var arrowOffsetX = Math.Clamp(anchorCenterX - cardLeft, 36, _cardWidth - 36);
        var arrowVis = anchorTop >= cardTop + _cardHeight - 4 ? Visibility.Visible : Visibility.Collapsed;
        Canvas.SetLeft(_arrowDiamond, arrowOffsetX - 7);
        Canvas.SetTop(_arrowDiamond, _cardHeight - 7);
        _arrowDiamond.Visibility = arrowVis;
        Canvas.SetLeft(_shadowArrowShape, arrowOffsetX - 7);
        Canvas.SetTop(_shadowArrowShape, _cardHeight - 7);
        _shadowArrowShape.Visibility = arrowVis;
    }

    private void ComputePreferredSize(double maxW, double maxH, out double width, out double height)
    {
        var redacted = _detail.IsSensitive && _app.CurrentSettings.RedactSecrets;
        if (redacted)
        {
            width = Math.Min(460, maxW);
            height = Math.Min(200, maxH);
            return;
        }

        if (_detail.SubKind == "color")
        {
            width = Math.Min(440, maxW);
            height = Math.Min(260, maxH);
            return;
        }

        if (_detail.Kind == "image")
        {
            width = Math.Min(560, maxW);
            if (_card.Width is > 0 && _card.Height is > 0)
            {
                var ratio = (double)_card.Width.Value / _card.Height.Value;
                var bodyH = Math.Clamp((width - 32) / Math.Max(0.35, ratio), 160, Math.Max(180, maxH - 68));
                height = Math.Min(maxH, bodyH + 68);
            }
            else
            {
                height = Math.Min(340, maxH);
            }
            return;
        }

        if (_detail.Kind == "files")
        {
            var count = ParseFilePaths(_detail.Content).Length;
            width = Math.Min(540, maxW);
            height = Math.Clamp(68 + 16 + Math.Max(1, count) * 46, 170, Math.Min(380, maxH));
            return;
        }

        if (_detail.SubKind == "url")
        {
            width = Math.Min(560, maxW);
            height = Math.Min(230, maxH);
            return;
        }

        // 文本 / 富文本：短文本紧凑、长文本铺开
        var len = _detail.Content.Length;
        var lines = _detail.Content.Split('\n').Length;
        width = len < 80 && lines <= 2 ? Math.Min(460, maxW) : Math.Min(640, maxW);
        var estimatedH = 68 + 36 + Math.Max(lines, (int)Math.Ceiling(len / 44.0)) * 24;
        height = Math.Clamp(estimatedH, 170, Math.Min(380, maxH));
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
            Width = 22,
            Height = 22,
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
                Background = UiHelpers.FrozenBrush(Color.FromArgb(0x1C, 0x16, 0x77, 0xFF)),
                Padding = new Thickness(7, 2, 7, 2),
                Margin = new Thickness(8, 0, 0, 0),
                VerticalAlignment = VerticalAlignment.Center,
                Child = new TextBlock
                {
                    Text = detail.Note,
                    FontSize = 11,
                    FontWeight = FontWeights.Medium,
                    MaxWidth = 200,
                    TextTrimming = TextTrimming.CharacterEllipsis,
                    Foreground = UiHelpers.FrozenBrush(Color.FromRgb(0x16, 0x77, 0xFF))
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
            VerticalAlignment = VerticalAlignment.Center,
            ToolTip = string.IsNullOrWhiteSpace(_card.SourceAppName) ? "本机" : _card.SourceAppName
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

        if (!string.IsNullOrWhiteSpace(_card.SourceAppIconHash))
        {
            var iconPath = _app.ResolveDataPath(Path.Combine("app-icons", $"{_card.SourceAppIconHash}.png"));
            if (File.Exists(iconPath))
            {
                var gen = _loadGeneration;
                _ = BitmapMemoryCache.LoadAsync(iconPath, decodePixelWidth: 80).ContinueWith(t =>
                {
                    if (t.Status != TaskStatus.RanToCompletion || t.Result is null) return;
                    var bmp = t.Result;
                    Dispatcher.BeginInvoke(() =>
                    {
                        if (_loadGeneration != gen) return;
                        holder.Background = Brushes.Transparent;
                        holder.Child = new System.Windows.Controls.Image
                        {
                            Source = bmp,
                            Width = 20,
                            Height = 20,
                            Stretch = Stretch.UniformToFill
                        };
                    });
                }, TaskScheduler.Default);
            }
        }

        return holder;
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
            var panel = new Grid { Margin = new Thickness(20, 8, 20, 10) };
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
                MaxHeight = 160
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

            var stack = new StackPanel { Margin = new Thickness(22, 10, 22, 10) };
            stack.Children.Add(new TextBlock
            {
                Text = host,
                FontSize = 15.5,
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
            var imgHost = new Grid { Margin = new Thickness(16, 8, 16, 8) };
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
                        var frame = new Border
                        {
                            CornerRadius = new CornerRadius(8),
                            BorderBrush = UiHelpers.FrozenBrush(_dark ? Color.FromArgb(0x24, 0xFF, 0xFF, 0xFF) : Color.FromArgb(0x18, 0x00, 0x00, 0x00)),
                            BorderThickness = new Thickness(0.75),
                            ClipToBounds = true,
                            HorizontalAlignment = HorizontalAlignment.Center,
                            VerticalAlignment = VerticalAlignment.Center,
                            Child = new System.Windows.Controls.Image
                            {
                                Source = bmp,
                                Stretch = Stretch.Uniform,
                                SnapsToDevicePixels = true
                            }
                        };
                        imgHost.Children.Add(frame);
                    });
                }, TaskScheduler.Default);
            }
            return;
        }

        if (detail.Kind == "files")
        {
            var paths = ParseFilePaths(detail.Content);
            var isRemoteUnready = string.Equals(detail.RemoteFileState, "available", StringComparison.OrdinalIgnoreCase);
            var stack = new StackPanel { Margin = new Thickness(10, 4, 10, 6) };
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
                    FontSize = 11.5,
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
                    FontSize = 12.5,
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
                    Padding = new Thickness(10, 6, 10, 6),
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
        var textBox = CreateSelectableTextBox(text, fontSize: 15, bold: false, mono: false);
        textBox.Padding = new Thickness(20, 8, 20, 10);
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
            Close();
            e.Handled = true;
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
            UiHelpers.FrozenBrush(dark ? Color.FromRgb(0x1E, 0x1E, 0x1E) : Color.FromRgb(0xFF, 0xFF, 0xFF)),
            null,
            new RectangleGeometry(new Rect(0, 0, 10, 10))));
        group.Children.Add(new GeometryDrawing(
            UiHelpers.FrozenBrush(dark ? Color.FromArgb(0x14, 0xFF, 0xFF, 0xFF) : Color.FromRgb(0xE2, 0xE8, 0xF0)),
            null,
            new EllipseGeometry(new Point(5, 5), 0.9, 0.9)));

        var brush = new DrawingBrush(group)
        {
            TileMode = TileMode.Tile,
            Viewport = new Rect(0, 0, 10, 10),
            ViewportUnits = BrushMappingMode.Absolute
        };
        brush.Freeze();
        return brush;
    }

    private static FlowDocument BuildLightweightHtmlDocument(string html, bool dark)
    {
        var doc = new FlowDocument
        {
            FontFamily = new FontFamily("Segoe UI, Microsoft YaHei UI"),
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
