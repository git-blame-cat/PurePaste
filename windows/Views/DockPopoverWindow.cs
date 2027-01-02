using System.Drawing;
using System.Globalization;
using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Effects;
using System.Windows.Media.Imaging;
using System.Windows.Shapes;
using System.Windows.Threading;
using Brush = System.Windows.Media.Brush;
using Color = System.Windows.Media.Color;
using ColorConverter = System.Windows.Media.ColorConverter;
using Cursors = System.Windows.Input.Cursors;
using Path = System.Windows.Shapes.Path;
using Point = System.Windows.Point;
using PurePaste.Platform;
using PurePaste.Storage;
using PurePaste.Sync;

namespace PurePaste.Views;

/// <summary>
/// 1:1 对齐 macOS NSPopover 的带底部一体化箭头大圆角毛玻璃气泡浮窗：
/// - 18px 矢量抗锯齿大圆角与底部圆润三角箭头合并为单条闭合贝塞尔路径（零拼接缝、零四角尖角）；
/// - 弹出定位瞬间采样正下方桌面区域并经 GPU 高斯模糊 + 与 Dock 主底栏完全一致的通透白雾/深炭雾叠色，
///   实现气泡与主界面 100% 同色同质感的通透玻璃效果，且 Win10 / Win11 像素级一致。
/// </summary>
public sealed class DockGlassPopupWindow : Window
{
    private const double ShadowPadX = 22;
    private const double ShadowPadTop = 18;
    private const double ShadowPadBottom = 24;
    private const double CornerRadius = 18;
    private const double ArrowHalfWidth = 16;
    private const double ArrowHeight = 11;

    private readonly double _cardWidth;
    private readonly double _maxBodyHeight;
    private readonly bool _dark;
    private readonly bool _nonActivating;
    private readonly Grid _bubbleHost;
    private readonly Grid _glassClipHost;
    private readonly Path _shadowPath;
    private readonly Image _backdropBlurImage;
    private readonly Path _innerHighlightPath;
    private readonly Path _borderPath;
    private readonly Border _contentWrap;
    private IntPtr _hwnd;
    private double _arrowCenterX;
    private bool _showArrow;
    private double? _pinnedBottomY;
    private double _capturedStripTop;
    private bool _hasBackdropStrip;
    private bool _deferInitialReveal;
    private bool _revealStarted;
    private bool _closed;
    private readonly CancellationTokenSource _closedCts = new();
    private readonly CancellationToken _closedToken;

    public CancellationToken ClosedToken => _closedToken;

    public DockGlassPopupWindow(Window owner, UIElement body, double width, double maxHeight, bool nonActivating = false)
    {
        Owner = owner;
        WindowStyle = WindowStyle.None;
        AllowsTransparency = true;
        ResizeMode = ResizeMode.NoResize;
        ShowInTaskbar = false;
        Topmost = true;
        ShowActivated = !nonActivating;
        Background = Brushes.Transparent;
        _cardWidth = width;
        _maxBodyHeight = Math.Max(100, maxHeight);
        _arrowCenterX = width / 2.0;
        Width = width + ShadowPadX * 2;
        SizeToContent = SizeToContent.Height;
        MaxHeight = _maxBodyHeight + ShadowPadTop + ShadowPadBottom + ArrowHeight;
        _nonActivating = nonActivating;

        _closedToken = _closedCts.Token;
        _dark = WindowMaterialService.IsDarkMode();
        UiHelpers.ApplyStandardTypography(this);
        Foreground = UiHelpers.PrimaryTextBrush(_dark);
        // 隔离 .NET 10 Fluent 主题默认 Button 最小高度，防止浮窗内小胶囊按钮、圆形图标与分段 Tab 被纵向撑高
        var popupButtonStyle = new Style(typeof(Button));
        popupButtonStyle.Setters.Add(new Setter(MinHeightProperty, 0.0));
        popupButtonStyle.Setters.Add(new Setter(MinWidthProperty, 0.0));
        Resources[typeof(Button)] = popupButtonStyle;

        // 1. 弹出前预模糊的桌面冻结位图（零实时 BlurEffect/BitmapCache 首帧闪烁）
        _backdropBlurImage = new Image
        {
            Stretch = Stretch.Fill,
            IsHitTestVisible = false
        };
        RenderOptions.SetBitmapScalingMode(_backdropBlurImage, BitmapScalingMode.Linear);
        var blurCanvas = new Canvas { IsHitTestVisible = false };
        Canvas.SetLeft(_backdropBlurImage, -20);
        Canvas.SetTop(_backdropBlurImage, -20);
        blurCanvas.Children.Add(_backdropBlurImage);

        // 2. 气泡浮窗单层柔雾叠色层（比主栏略厚，保证深浅壁纸下文字均清晰）
        var allowGlass = WindowMaterialService.IsTransparencyAllowed();
        var tintLayer = new Border
        {
            Background = LiquidGlassBackdrop.TintBrush(_dark, allowGlass, isPopover: true),
            IsHitTestVisible = false
        };

        // 3. 气泡正文内容区（作为唯一高度驱动源，不锁死父容器 Height，支持异步加载与切 Tab 自由伸缩）
        _contentWrap = new Border
        {
            Width = width,
            MinHeight = 80,
            MaxHeight = _maxBodyHeight,
            VerticalAlignment = VerticalAlignment.Top,
            Padding = new Thickness(14, 12, 14, 12),
            Child = body
        };
        RenderOptions.SetClearTypeHint(_contentWrap, ClearTypeHint.Enabled);
        TextOptions.SetTextRenderingMode(_contentWrap, TextRenderingMode.ClearType);

        // 3.5 内圈 1px 玻璃高光（置于零布局 Canvas 中，避免 Path 包围盒锁死容器无法缩高）
        _innerHighlightPath = new Path
        {
            Fill = Brushes.Transparent,
            Stroke = LiquidGlassBackdrop.InnerHighlightBrush(_dark),
            StrokeThickness = 2.0,
            IsHitTestVisible = false
        };
        var innerHighlightCanvas = new Canvas { IsHitTestVisible = false };
        innerHighlightCanvas.Children.Add(_innerHighlightPath);

        _glassClipHost = new Grid { Width = width };
        _glassClipHost.Children.Add(blurCanvas);
        _glassClipHost.Children.Add(tintLayer);
        _glassClipHost.Children.Add(innerHighlightCanvas);
        _glassClipHost.Children.Add(_contentWrap);

        // 4. 一体化 0.9px 细腻外轮廓描边（置于零布局 Canvas，零拼接缝且不干扰高度自适应）
        _borderPath = new Path
        {
            Fill = Brushes.Transparent,
            Stroke = LiquidGlassBackdrop.OuterRimBrush(_dark),
            StrokeThickness = 0.9,
            IsHitTestVisible = false
        };
        var borderCanvas = new Canvas { IsHitTestVisible = false };
        borderCanvas.Children.Add(_borderPath);

        _bubbleHost = new Grid { Width = width };
        _bubbleHost.Children.Add(_glassClipHost);
        _bubbleHost.Children.Add(borderCanvas);
        _contentWrap.SizeChanged += (_, _) => RebuildBubbleGeometry();

        // 独立底层同形阴影兄弟层：置于零布局 Canvas 中，既杜绝 ClearType 字体发糊，又不阻碍内容动态增减高度
        _shadowPath = new Path
        {
            Fill = UiHelpers.FrozenBrush(_dark ? Color.FromRgb(0x1F, 0x20, 0x24) : Color.FromRgb(0xF5, 0xF7, 0xFA)),
            IsHitTestVisible = false,
            Effect = new DropShadowEffect
            {
                Color = Colors.Black,
                BlurRadius = 18,
                ShadowDepth = 4,
                Direction = 270,
                Opacity = LiquidGlassBackdrop.ShadowOpacity(_dark),
                RenderingBias = RenderingBias.Quality
            }
        };
        var shadowCanvas = new Canvas { IsHitTestVisible = false };
        shadowCanvas.Children.Add(_shadowPath);

        var shadowHost = new Grid
        {
            Background = Brushes.Transparent,
            Margin = new Thickness(ShadowPadX, ShadowPadTop, ShadowPadX, ShadowPadBottom)
        };
        shadowHost.Children.Add(shadowCanvas);
        shadowHost.Children.Add(_bubbleHost);

        var outerHost = new Grid { Background = Brushes.Transparent };
        outerHost.Children.Add(shadowHost);
        Content = outerHost;

        PreviewKeyDown += (_, e) =>
        {
            if (e.Key == Key.Escape)
            {
                e.Handled = true;
                Close();
            }
        };

        Closed += (_, _) =>
        {
            _closed = true;
            try { _closedCts.Cancel(); } catch { }
            _closedCts.Dispose();
        };
        Deactivated += (_, _) =>
        {
            if (!_closed && !_nonActivating && owner is DockWindow dock)
                dock.HandleOwnedPopupDeactivated(this);
        };

        SourceInitialized += (_, _) =>
        {
            _hwnd = new WindowInteropHelper(this).Handle;
            if (_hwnd != IntPtr.Zero)
            {
                Win32Native.SetWindowCloaked(_hwnd, true);
                if (_nonActivating)
                {
                    var ex = Win32Native.GetWindowLong(_hwnd, Win32Native.GWL_EXSTYLE)
                        | Win32Native.WS_EX_TOOLWINDOW
                        | Win32Native.WS_EX_NOACTIVATE;
                    Win32Native.SetWindowLong(_hwnd, Win32Native.GWL_EXSTYLE, ex);
                }
            }
            if (!_deferInitialReveal)
            {
                _ = RevealAfterRenderAsync();
            }
            else
            {
                // 安全兜底：异步内容超时未回填时也必须揭幕，避免气泡永久隐身
                _ = RevealAfterSafetyDelayAsync(180);
            }
        };
    }

    /// <summary>标记本气泡首次显示需等待异步内容加载完成后再揭幕（消除空态→撑开跳动）。</summary>
    public void DeferInitialReveal() => _deferInitialReveal = true;

    /// <summary>异步首屏内容已写入视觉树，等待合成帧就绪后立即揭幕。</summary>
    public void MarkInitialContentReady() => _ = RevealAfterRenderAsync();

    private async Task RevealAfterSafetyDelayAsync(int timeoutMs)
    {
        await Task.Delay(timeoutMs);
        if (!_closed && !_revealStarted)
            await RevealAfterRenderAsync();
    }

    private async Task RevealAfterRenderAsync()
    {
        if (_closed || _revealStarted) return;
        _revealStarted = true;
        await Dispatcher.Yield(DispatcherPriority.Loaded);
        if (_closed) return;
        await LiquidGlassBackdrop.WaitForRenderedFramesAsync(Dispatcher, frames: 2, timeoutMs: 120);
        if (_closed || _hwnd == IntPtr.Zero) return;
        Win32Native.SetWindowCloaked(_hwnd, false);
    }

    public bool ContainsScreenPoint(int x, int y)
    {
        var h = _hwnd != IntPtr.Zero ? _hwnd : new WindowInteropHelper(this).Handle;
        return h != IntPtr.Zero && Win32Native.GetWindowRect(h, out var rect) && rect.Contains(x, y);
    }

    /// <summary>锚定到指定顶栏按钮正上方，并在定位后实时采样正下方背景渲染一体化毛玻璃。</summary>
    public void PositionAboveAnchor(FrameworkElement anchor, Rect screenBounds, double gap = 2)
    {
        _showArrow = true;
        // 先归零 Margin 再 Measure，避免 DesiredSize.Height 把 ArrowHeight 重复算两次导致整张气泡偏高 11px
        _contentWrap.Margin = new Thickness(0);
        var maxBodyH = Math.Max(100, MaxHeight - ShadowPadTop - ShadowPadBottom - ArrowHeight);
        _contentWrap.Measure(new System.Windows.Size(_cardWidth, maxBodyH));
        var cardBodyH = Math.Min(maxBodyH, Math.Max(80, _contentWrap.DesiredSize.Height));
        _contentWrap.Margin = new Thickness(0, 0, 0, ArrowHeight);
        var totalH = cardBodyH + ArrowHeight;

        var dpi = VisualTreeHelper.GetDpi(anchor);
        var sx = dpi.DpiScaleX > 0 ? dpi.DpiScaleX : 1.0;
        var sy = dpi.DpiScaleY > 0 ? dpi.DpiScaleY : 1.0;

        var screenPt = anchor.PointToScreen(new Point(0, 0));
        var anchorLeft = screenPt.X / sx;
        var anchorTop = screenPt.Y / sy;
        var anchorCenterX = anchorLeft + anchor.ActualWidth / 2.0;

        var cardW = _cardWidth;
        var cardLeft = Math.Clamp(anchorCenterX - cardW / 2.0, screenBounds.Left + 16, screenBounds.Right - cardW - 16);
        var targetBottomY = anchorTop - gap;
        var cardTop = targetBottomY - totalH;
        _pinnedBottomY = targetBottomY;
        if (cardTop < screenBounds.Top + 14)
        {
            _showArrow = false;
            _pinnedBottomY = null;
            _contentWrap.Margin = new Thickness(0);
            cardTop = Math.Min(screenBounds.Bottom - cardBodyH - 16, anchorTop + anchor.ActualHeight + gap);
            totalH = cardBodyH;
        }

        _arrowCenterX = Math.Clamp(anchorCenterX - cardLeft, CornerRadius + ArrowHalfWidth + 6, cardW - CornerRadius - ArrowHalfWidth - 6);
        RebuildBubbleGeometry(cardBodyH);

        // 预采一条覆盖最大可伸展高度的背景条（四边严格钳位在屏幕边界内，杜绝屏外纯黑渗入）
        var maxTotalH = _maxBodyHeight + (_showArrow ? ArrowHeight : 0);
        var stripLeft = Math.Max(screenBounds.Left, cardLeft - 20);
        var stripRight = Math.Min(screenBounds.Right, cardLeft + cardW + 20);
        var stripTop = _showArrow
            ? Math.Max(screenBounds.Top, targetBottomY - maxTotalH - 20)
            : Math.Max(screenBounds.Top, cardTop - 20);
        var stripBottom = Math.Min(screenBounds.Bottom, (_showArrow ? targetBottomY : cardTop + maxTotalH) + 20);
        var stripW = Math.Max(4, stripRight - stripLeft);
        var stripH = Math.Max(totalH, stripBottom - stripTop);
        CaptureBackdropStrip(stripLeft, stripTop, stripW, stripH, cardLeft, cardTop, sx, sy);

        Left = cardLeft - ShadowPadX;
        Top = cardTop - ShadowPadTop;
    }

    public void PositionCenteredAboveDock(Window dock, Rect screenBounds, double gap = 12)
    {
        _showArrow = false;
        _pinnedBottomY = null;
        _contentWrap.Margin = new Thickness(0);
        var maxBodyH = Math.Max(100, MaxHeight - ShadowPadTop - ShadowPadBottom);
        _contentWrap.Measure(new System.Windows.Size(_cardWidth, maxBodyH));
        var cardH = Math.Min(maxBodyH, Math.Max(80, _contentWrap.DesiredSize.Height));

        var dpi = VisualTreeHelper.GetDpi(dock);
        var sx = dpi.DpiScaleX > 0 ? dpi.DpiScaleX : 1.0;
        var sy = dpi.DpiScaleY > 0 ? dpi.DpiScaleY : 1.0;

        var cardW = _cardWidth;
        var cardLeft = Math.Clamp(dock.Left + (dock.Width - cardW) / 2.0, screenBounds.Left + 16, screenBounds.Right - cardW - 16);
        var dockVisualTop = dock.Top + DockWindow.ShadowPadTop;
        var cardTop = Math.Max(screenBounds.Top + 14, dockVisualTop - cardH - gap);

        RebuildBubbleGeometry(cardH);
        var stripLeft = Math.Max(screenBounds.Left, cardLeft - 20);
        var stripTop = Math.Max(screenBounds.Top, cardTop - 20);
        var stripRight = Math.Min(screenBounds.Right, cardLeft + cardW + 20);
        var stripBottom = Math.Min(screenBounds.Bottom, cardTop + cardH + 20);
        CaptureBackdropStrip(stripLeft, stripTop, Math.Max(4, stripRight - stripLeft), Math.Max(4, stripBottom - stripTop), cardLeft, cardTop, sx, sy);

        Left = cardLeft - ShadowPadX;
        Top = cardTop - ShadowPadTop;
    }

    private void RebuildBubbleGeometry(double? knownBodyHeight = null)
    {
        var w = _cardWidth;
        var bodyH = knownBodyHeight ?? (_contentWrap.ActualHeight > 0 ? _contentWrap.ActualHeight : _contentWrap.DesiredSize.Height);
        if (bodyH <= 0) bodyH = 140;
        var totalH = bodyH + (_showArrow ? ArrowHeight : 0);
        var geom = BuildBubblePathGeometry(w, bodyH, CornerRadius, _showArrow, _arrowCenterX, ArrowHalfWidth, ArrowHeight);
        _glassClipHost.Clip = geom;
        _shadowPath.Data = geom;
        _innerHighlightPath.Data = geom;
        _borderPath.Data = geom;
        // 内容高度动态变化（例如异步加载局域网设备或切换云端同步 Tab）时锁定底部箭头尖坐标，向上伸展并同步平移预采背景条
        if (knownBodyHeight is null && _showArrow && _pinnedBottomY is double bottomY)
        {
            var newCardTop = bottomY - totalH;
            var pinnedTop = newCardTop - ShadowPadTop;
            if (Math.Abs(Top - pinnedTop) > 0.5) Top = pinnedTop;
            if (_hasBackdropStrip)
                Canvas.SetTop(_backdropBlurImage, _capturedStripTop - newCardTop);
        }
    }

    /// <summary>生成单条闭合的「18px 圆角矩形 + 底部平滑贝塞尔三角箭头」矢量路径（零拼接缝）。</summary>
    private static Geometry BuildBubblePathGeometry(
        double w, double h, double r, bool withArrow, double arrowX, double arrowHalfW, double arrowH)
    {
        var g = new StreamGeometry();
        using (var ctx = g.Open())
        {
            ctx.BeginFigure(new Point(r, 0), isFilled: true, isClosed: true);
            // 顶边 + 右上圆角
            ctx.LineTo(new Point(w - r, 0), true, false);
            ctx.ArcTo(new Point(w, r), new System.Windows.Size(r, r), 0, false, SweepDirection.Clockwise, true, false);
            // 右边 + 右下圆角
            ctx.LineTo(new Point(w, h - r), true, false);
            ctx.ArcTo(new Point(w - r, h), new System.Windows.Size(r, r), 0, false, SweepDirection.Clockwise, true, false);

            // 底边（1:1 对齐 macOS NSPopover：宽根平滑圆角过渡 + 严格 G1 连续 45° 直线斜边 + 柔润圆角尖端）
            if (withArrow)
            {
                var ax = Math.Clamp(arrowX, r + arrowHalfW + 4, w - r - arrowHalfW - 4);
                ctx.LineTo(new Point(ax + 16.0, h), true, false);
                ctx.QuadraticBezierTo(new Point(ax + 12.0, h), new Point(ax + 9.17, h + 2.83), true, false);
                ctx.LineTo(new Point(ax + 3.0, h + 9.0), true, false);
                ctx.QuadraticBezierTo(new Point(ax, h + 12.0), new Point(ax - 3.0, h + 9.0), true, false);
                ctx.LineTo(new Point(ax - 9.17, h + 2.83), true, false);
                ctx.QuadraticBezierTo(new Point(ax - 12.0, h), new Point(ax - 16.0, h), true, false);
            }

            // 左下圆角 + 左边 + 左上圆角
            ctx.LineTo(new Point(r, h), true, false);
            ctx.ArcTo(new Point(0, h - r), new System.Windows.Size(r, r), 0, false, SweepDirection.Clockwise, true, false);
            ctx.LineTo(new Point(0, r), true, false);
            ctx.ArcTo(new Point(r, 0), new System.Windows.Size(r, r), 0, false, SweepDirection.Clockwise, true, false);
        }
        g.Freeze();
        return g;
    }

    private void CaptureBackdropStrip(
        double stripLeft, double stripTop, double stripWidth, double stripHeight, double initialCardLeft, double initialCardTop, double sx, double sy)
    {
        var bmp = LiquidGlassBackdrop.CaptureScreenRegion(stripLeft, stripTop, stripWidth, stripHeight, sx, sy);
        _backdropBlurImage.Source = bmp;
        if (bmp is null)
        {
            _hasBackdropStrip = false;
            return;
        }
        _capturedStripTop = stripTop;
        _hasBackdropStrip = true;
        _backdropBlurImage.Width = stripWidth;
        _backdropBlurImage.Height = stripHeight;
        Canvas.SetLeft(_backdropBlurImage, stripLeft - initialCardLeft);
        Canvas.SetTop(_backdropBlurImage, stripTop - initialCardTop);
    }
}

/// <summary>1:1 对齐 macOS DockSyncPopovers 的轻量化毛玻璃浮层工厂。</summary>
internal static class DockPopovers
{
    private static readonly string[] GroupPalette =
    [
        "#007AFF", "#34C759", "#FF9500", "#FF3B30",
        "#AF52DE", "#FF2D55", "#5AC8FA", "#8E8E93"
    ];

    public static DockGlassPopupWindow CreateLanPopover(App app, DockWindow owner)
    {
        var dark = WindowMaterialService.IsDarkMode();
        var root = new StackPanel();
        string? copiedChip = null;

        // 顶栏：标题 + 在线率胶囊 + 重连/刷新/设置图标按钮
        var header = new DockPanel { Margin = new Thickness(0, 0, 0, 10) };
        var rightBtns = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        var reconnectBtn = CircleActionIcon("RefreshCw", "重连全部局域网设备", dark);
        var settingsBtn = CircleActionIcon("Settings", "打开同步设置", dark);
        rightBtns.Children.Add(reconnectBtn);
        rightBtns.Children.Add(settingsBtn);
        DockPanel.SetDock(rightBtns, Dock.Right);
        header.Children.Add(rightBtns);

        var titleCluster = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        titleCluster.Children.Add(new TextBlock { Text = "局域网同步", FontSize = 14, FontWeight = FontWeights.SemiBold, VerticalAlignment = VerticalAlignment.Center });
        var ratioBadgeText = new TextBlock { FontSize = 11, FontFamily = UiHelpers.MonoFontFamily, FontWeight = FontWeights.Medium };
        var ratioBadge = new Border
        {
            CornerRadius = new CornerRadius(9),
            Padding = new Thickness(6, 2, 6, 2),
            Margin = new Thickness(6, 0, 0, 0),
            VerticalAlignment = VerticalAlignment.Center,
            Visibility = Visibility.Collapsed,
            Child = ratioBadgeText
        };
        titleCluster.Children.Add(ratioBadge);
        header.Children.Add(titleCluster);
        root.Children.Add(header);

        // 状态摘要卡
        var summaryHolder = new Border
        {
            CornerRadius = new CornerRadius(10),
            Background = CardTint(dark, strong: true),
            Padding = new Thickness(10, 9, 10, 9),
            Margin = new Thickness(0, 0, 0, 10)
        };
        root.Children.Add(summaryHolder);

        // 设备列表
        var peerStack = new StackPanel();
        var scroll = new ScrollViewer
        {
            MaxHeight = 230,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            Content = peerStack
        };
        root.Children.Add(scroll);

        var popup = new DockGlassPopupWindow(owner, root, width: 356, maxHeight: 430);
        popup.DeferInitialReveal();
        var loadSeq = 0;

        async Task LoadPeersAsync()
        {
            var seq = ++loadSeq;
            var ct = popup.ClosedToken;
            if (ct.IsCancellationRequested) return;
            try
            {
                var syncState = await app.GetSyncStateAsync(ct);
                var spaceTitle = string.IsNullOrWhiteSpace(syncState.SpaceName) ? "我的同步空间" : syncState.SpaceName;
                var lanEnabled = app.CurrentSettings.EffectiveLanEnabled;
                var peers = await app.UiStore.GetPeersAsync(ct);
                if (ct.IsCancellationRequested || seq != loadSeq) return;
                peerStack.Children.Clear();
                var online = app.OnlinePeerIds;
                var sorted = peers
                    .OrderByDescending(p => !p.IsRevoked && online.Contains(p.DeviceId))
                    .ThenBy(p => p.IsRevoked)
                    .ThenBy(p => p.DeviceName, StringComparer.CurrentCultureIgnoreCase)
                    .ToArray();
                var activeCount = sorted.Count(p => !p.IsRevoked);
                var onlineCount = sorted.Count(p => !p.IsRevoked && online.Contains(p.DeviceId));

                if (lanEnabled && activeCount > 0)
                {
                    ratioBadge.Visibility = Visibility.Visible;
                    ratioBadgeText.Text = $"{onlineCount}/{activeCount}";
                    var ok = onlineCount > 0;
                    ratioBadge.Background = UiHelpers.FrozenBrush(ok ? Color.FromArgb(0x24, 0x22, 0xC5, 0x5E) : Color.FromArgb(0x20, 0x80, 0x80, 0x80));
                    ratioBadgeText.Foreground = UiHelpers.FrozenBrush(ok ? Color.FromRgb(0x16, 0xA3, 0x4A) : Color.FromRgb(0x6B, 0x72, 0x80));
                }
                else
                {
                    ratioBadge.Visibility = Visibility.Collapsed;
                }

                // 摘要卡内容
                var stateColor = !lanEnabled
                    ? Color.FromRgb(0x6B, 0x72, 0x80)
                    : (onlineCount > 0 ? Color.FromRgb(0x22, 0xC5, 0x5E) : Color.FromRgb(0x6B, 0x72, 0x80));
                var sumRow = new DockPanel();
                var iconBox = new Border
                {
                    Width = 30,
                    Height = 30,
                    CornerRadius = new CornerRadius(8),
                    Background = UiHelpers.FrozenBrush(Color.FromArgb(0x24, stateColor.R, stateColor.G, stateColor.B)),
                    Margin = new Thickness(0, 0, 10, 0),
                    VerticalAlignment = VerticalAlignment.Top,
                    Child = new LucideIcon { Glyph = lanEnabled ? "Wifi" : "WifiOff", Size = 15, StrokeThickness = 2.0, IconBrush = UiHelpers.FrozenBrush(stateColor) }
                };
                DockPanel.SetDock(iconBox, Dock.Left);
                sumRow.Children.Add(iconBox);

                var sumInfo = new StackPanel();
                var headRow = new DockPanel();
                if (lanEnabled)
                {
                    var spacePill = SmallPill(spaceTitle, dark ? Color.FromArgb(0x22, 0xFF, 0xFF, 0xFF) : Color.FromArgb(0x14, 0x00, 0x00, 0x00),
                        dark ? Color.FromRgb(0xD4, 0xD4, 0xD4) : Color.FromRgb(0x52, 0x52, 0x52));
                    DockPanel.SetDock(spacePill, Dock.Right);
                    headRow.Children.Add(spacePill);
                }
                headRow.Children.Add(new TextBlock
                {
                    Text = !lanEnabled
                        ? "局域网同步已关闭"
                        : (onlineCount > 0 ? $"局域网就绪 · 已连接 {onlineCount} 台设备" : "局域网就绪 · 等待发现同空间设备"),
                    FontSize = 12.5,
                    FontWeight = FontWeights.SemiBold,
                    TextTrimming = TextTrimming.CharacterEllipsis
                });
                sumInfo.Children.Add(headRow);

                if (lanEnabled)
                {
                    sumInfo.Children.Add(new TextBlock
                    {
                        Text = $"本机：{app.Identity.DeviceName} · 端口 {app.LocalPort}",
                        FontSize = 11,
                        Foreground = UiHelpers.SecondaryTextBrush(dark),
                        Margin = new Thickness(0, 3, 0, 0)
                    });
                }
                else
                {
                    sumInfo.Children.Add(new TextBlock
                    {
                        Text = "开启后可在同一局域网内直连同步剪贴板与大文件。",
                        FontSize = 11,
                        Foreground = UiHelpers.SecondaryTextBrush(dark),
                        TextWrapping = TextWrapping.Wrap,
                        Margin = new Thickness(0, 3, 0, 6)
                    });
                    var goBtn = AccentPillButton("前往同步设置");
                    goBtn.HorizontalAlignment = HorizontalAlignment.Left;
                    goBtn.Click += (_, _) => { popup.Close(); app.ShowSettings(4); };
                    sumInfo.Children.Add(goBtn);
                }
                sumRow.Children.Add(sumInfo);
                summaryHolder.Child = sumRow;

                if (sorted.Length == 0)
                {
                    if (lanEnabled)
                    {
                        peerStack.Children.Add(new Border
                        {
                            CornerRadius = new CornerRadius(9),
                            Background = CardTint(dark, strong: false),
                            Padding = new Thickness(12, 12, 12, 12),
                            Child = new StackPanel
                            {
                                HorizontalAlignment = HorizontalAlignment.Center,
                                Children =
                                {
                                    new TextBlock { Text = "暂未配对同空间设备", FontSize = 12, FontWeight = FontWeights.Medium, HorizontalAlignment = HorizontalAlignment.Center },
                                    new TextBlock { Text = "确保设备在同一局域网，并在同步设置中完成配对", FontSize = 11, Foreground = UiHelpers.SecondaryTextBrush(dark), TextAlignment = TextAlignment.Center, TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 3, 0, 0) }
                                }
                            }
                        });
                    }
                    return;
                }

                foreach (var p in sorted)
                {
                    var isOnline = !p.IsRevoked && online.Contains(p.DeviceId);
                    var accent = p.IsRevoked
                        ? Color.FromRgb(0xEF, 0x44, 0x44)
                        : (isOnline ? Color.FromRgb(0x22, 0xC5, 0x5E) : Color.FromRgb(0x6B, 0x72, 0x80));

                    var cardStack = new StackPanel();
                    var row = new DockPanel();

                    var platIcon = new Border
                    {
                        Width = 26,
                        Height = 26,
                        CornerRadius = new CornerRadius(7),
                        Background = UiHelpers.FrozenBrush(Color.FromArgb(0x22, accent.R, accent.G, accent.B)),
                        Margin = new Thickness(0, 0, 8, 0),
                        VerticalAlignment = VerticalAlignment.Center,
                        Child = new LucideIcon { Glyph = PlatformGlyph(p.Platform), Size = 13, StrokeThickness = 1.9, IconBrush = UiHelpers.FrozenBrush(accent) }
                    };
                    DockPanel.SetDock(platIcon, Dock.Left);

                    var statusBadge = SmallPill(
                        p.IsRevoked ? "已撤销" : isOnline ? "在线" : "离线",
                        Color.FromArgb(0x20, accent.R, accent.G, accent.B),
                        p.IsRevoked ? Color.FromRgb(0xDC, 0x26, 0x26) : isOnline ? Color.FromRgb(0x16, 0xA3, 0x4A) : Color.FromRgb(0x6B, 0x72, 0x80));
                    DockPanel.SetDock(statusBadge, Dock.Right);

                    row.Children.Add(statusBadge);
                    row.Children.Add(platIcon);

                    var info = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
                    info.Children.Add(new TextBlock { Text = p.DeviceName, FontSize = 12, FontWeight = FontWeights.Medium, TextTrimming = TextTrimming.CharacterEllipsis });
                    info.Children.Add(new TextBlock
                    {
                        Text = $"{FormatPlatform(p.Platform)} · {FormatRelativeTime(p.LastSeenAt)}",
                        FontSize = 11,
                        Foreground = UiHelpers.SecondaryTextBrush(dark)
                    });
                    row.Children.Add(info);
                    cardStack.Children.Add(row);

                    if (isOnline && !string.IsNullOrWhiteSpace(p.Host) && p.Port is > 0)
                    {
                        var addr = $"{p.Host}:{p.Port}";
                        var isCopied = string.Equals(copiedChip, addr, StringComparison.Ordinal);
                        var addrChip = BuildCopyChip(addr, isCopied ? "已复制地址" : addr, isCopied, dark, async () =>
                        {
                            try { System.Windows.Clipboard.SetText(addr); } catch { }
                            copiedChip = addr;
                            await LoadPeersAsync();
                            try { await Task.Delay(1400, popup.ClosedToken); }
                            catch (OperationCanceledException) { return; }
                            if (copiedChip == addr && !popup.ClosedToken.IsCancellationRequested && popup.IsVisible)
                            {
                                copiedChip = null;
                                await LoadPeersAsync();
                            }
                        });
                        addrChip.Margin = new Thickness(34, 5, 0, 0);
                        cardStack.Children.Add(addrChip);
                    }

                    peerStack.Children.Add(new Border
                    {
                        CornerRadius = new CornerRadius(9),
                        Background = CardTint(dark, strong: false),
                        Padding = new Thickness(9, 7, 9, 7),
                        Margin = new Thickness(0, 0, 0, 6),
                        Child = cardStack
                    });
                }
            }
            catch { }
        }

        reconnectBtn.Click += async (_, _) =>
        {
            app.ForceReconnect();
            try { await Task.Delay(350, popup.ClosedToken); }
            catch (OperationCanceledException) { return; }
            await LoadPeersAsync();
        };
        settingsBtn.Click += (_, _) => { popup.Close(); app.ShowSettings(4); };
        popup.Loaded += async (_, _) =>
        {
            try { await LoadPeersAsync(); }
            finally { popup.MarkInitialContentReady(); }
        };
        return popup;
    }

    public static DockGlassPopupWindow CreateCloudPopover(App app, DockWindow owner)
    {
        var dark = WindowMaterialService.IsDarkMode();
        var configured = app.CurrentSettings.EffectiveHubEnabled;
        var cachedDevices = configured ? app.LastCloudDevices : null;
        var root = new StackPanel();
        var activeTab = 0; // 0=概览, 1=设备, 2=记录
        string? copiedChip = null;
        HubSpaceStatus? hubStatus = cachedDevices?.HubStatus;
        IReadOnlyList<HubDeviceItem> devices = cachedDevices?.Devices ?? [];
        List<DecryptedCloudRecord> records = [];
        int totalRecords = hubStatus?.ItemCount ?? 0;
        long? nextBeforeSeq = null;
        bool loadingSummary = false;
        bool loadingRecords = false;
        bool recordsLoaded = false;
        string? summaryError = null;
        string? recordsError = null;
        string spaceTitle = app.ActiveSpaceName;
        var previewThumbs = new Dictionary<string, BitmapImage?>(StringComparer.Ordinal);
        var thumbLoadingKeys = new HashSet<string>(StringComparer.Ordinal);
        var activeThumbHosts = new Dictionary<string, List<Border>>(StringComparer.Ordinal);

        // 顶栏：标题 + 连接态胶囊 + 重连/刷新/展开/设置
        var header = new DockPanel { Margin = new Thickness(0, 0, 0, 10) };
        var rightBtns = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        var reconnectBtn = CircleActionIcon("Zap", "重新连接云端", dark);
        var refreshBtn = CircleActionIcon("RefreshCw", "刷新云端状态与记录", dark);
        var openFullBtn = CircleActionIcon("ExternalLink", "打开完整云端管理窗口", dark);
        var settingsBtn = CircleActionIcon("Settings", "打开同步设置", dark);
        if (configured)
        {
            rightBtns.Children.Add(reconnectBtn);
            rightBtns.Children.Add(refreshBtn);
            rightBtns.Children.Add(openFullBtn);
        }
        rightBtns.Children.Add(settingsBtn);
        DockPanel.SetDock(rightBtns, Dock.Right);
        header.Children.Add(rightBtns);

        var (badgeText, badgeBg, badgeFg) = !configured
            ? ("未启用", Color.FromArgb(0x20, 0x80, 0x80, 0x80), Color.FromRgb(0x6B, 0x72, 0x80))
            : app.HubConnectionState switch
            {
                HubConnectionState.Connected => ("已连接", Color.FromArgb(0x24, 0x22, 0xC5, 0x5E), Color.FromRgb(0x16, 0xA3, 0x4A)),
                HubConnectionState.Connecting => ("连接中", Color.FromArgb(0x24, 0x00, 0x7A, 0xFF), Color.FromRgb(0x00, 0x7A, 0xFF)),
                _ => ("重连中", Color.FromArgb(0x24, 0xF5, 0x9E, 0x0B), Color.FromRgb(0xD9, 0x77, 0x06))
            };
        var titleCluster = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        titleCluster.Children.Add(new TextBlock { Text = "云端同步", FontSize = 14, FontWeight = FontWeights.SemiBold, VerticalAlignment = VerticalAlignment.Center });
        var statePill = SmallPill(badgeText, badgeBg, badgeFg);
        statePill.Margin = new Thickness(6, 0, 0, 0);
        titleCluster.Children.Add(statePill);
        header.Children.Add(titleCluster);
        root.Children.Add(header);

        // 3-Tab 分段切换器（仅已配置时显示）
        var tabBar = new Grid();
        var tabContainer = new Border
        {
            CornerRadius = new CornerRadius(8),
            Background = UiHelpers.FrozenBrush(dark ? Color.FromArgb(0x18, 0xFF, 0xFF, 0xFF) : Color.FromArgb(0x10, 0x00, 0x00, 0x00)),
            Padding = new Thickness(2.5),
            Margin = new Thickness(0, 0, 0, 10),
            Visibility = configured ? Visibility.Visible : Visibility.Collapsed,
            Child = tabBar
        };
        if (configured) root.Children.Add(tabContainer);

        var bodyHost = new StackPanel();
        root.Children.Add(bodyHost);

        var popup = new DockGlassPopupWindow(owner, root, width: 392, maxHeight: 480);
        if (configured && cachedDevices is null)
            popup.DeferInitialReveal();

        void UpdateRefreshButtonState()
        {
            var busy = loadingSummary || loadingRecords;
            refreshBtn.IsEnabled = !busy;
            refreshBtn.Opacity = busy ? 0.42 : 1.0;
            refreshBtn.ToolTip = busy ? "正在刷新云端状态…" : "刷新云端状态与记录";
        }

        async Task EnsureCloudThumbnailAsync(DecryptedCloudRecord rec)
        {
            if (string.IsNullOrWhiteSpace(rec.ImageBlobId) || !rec.ImageBlobAvailable) return;
            var key = rec.ImageBlobId;
            if (!thumbLoadingKeys.Add(key)) return;
            var ct = popup.ClosedToken;
            try
            {
                var filePath = await app.LoadCloudRecordImageAsync(rec, ct);
                if (ct.IsCancellationRequested || string.IsNullOrWhiteSpace(filePath) || !File.Exists(filePath))
                {
                    if (!ct.IsCancellationRequested) previewThumbs[key] = null;
                    return;
                }
                var bmp = await Task.Run(() =>
                {
                    try
                    {
                        var img = new BitmapImage();
                        img.BeginInit();
                        img.CacheOption = BitmapCacheOption.OnLoad;
                        img.DecodePixelWidth = 160;
                        img.UriSource = new Uri(filePath, UriKind.Absolute);
                        img.EndInit();
                        img.Freeze();
                        return img;
                    }
                    catch { return null; }
                }, ct);
                previewThumbs[key] = bmp;
                if (!ct.IsCancellationRequested && bmp is not null && activeThumbHosts.TryGetValue(key, out var hosts))
                {
                    foreach (var host in hosts)
                    {
                        host.Child = new Image
                        {
                            Source = bmp,
                            Stretch = Stretch.UniformToFill
                        };
                    }
                }
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
            catch { previewThumbs[key] = null; }
            finally { thumbLoadingKeys.Remove(key); }
        }

        void RenderTabs()
        {
            if (!configured) return;
            tabBar.Children.Clear();
            tabBar.ColumnDefinitions.Clear();
            var recordCount = totalRecords > 0 ? totalRecords : (hubStatus?.ItemCount ?? records.Count);
            var labels = new[]
            {
                "概览",
                $"设备 ({devices.Count})",
                $"记录 ({recordCount})"
            };
            for (var i = 0; i < 3; i++)
            {
                tabBar.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                var idx = i;
                var selected = activeTab == idx;
                var btn = new Button
                {
                    HorizontalAlignment = HorizontalAlignment.Stretch,
                    VerticalAlignment = VerticalAlignment.Stretch,
                    MinHeight = 0,
                    Content = new TextBlock
                    {
                        Text = labels[idx],
                        FontSize = 12,
                        FontWeight = FontWeights.Normal,
                        Foreground = selected ? UiHelpers.PrimaryTextBrush(dark) : UiHelpers.SecondaryTextBrush(dark)
                    },
                    Background = selected
                        ? UiHelpers.FrozenBrush(dark ? Color.FromArgb(0x32, 0xFF, 0xFF, 0xFF) : Color.FromRgb(0xFF, 0xFF, 0xFF))
                        : Brushes.Transparent,
                    BorderThickness = new Thickness(0),
                    Padding = new Thickness(6, 4.5, 6, 4.5),
                    Cursor = Cursors.Hand,
                    Template = PlainButtonTemplate(6)
                };
                btn.Click += (_, _) =>
                {
                    activeTab = idx;
                    RenderTabs();
                    RenderBody();
                    if (idx == 2 && !recordsLoaded && !loadingRecords)
                        _ = LoadRecordsAsync(reset: true);
                };
                Grid.SetColumn(btn, idx);
                tabBar.Children.Add(btn);
            }
        }

        void RenderBody()
        {
            bodyHost.Children.Clear();
            activeThumbHosts.Clear();
            if (!configured || activeTab == 0)
            {
                var isCatchingUp = configured && app.IsHubConnected && app.HubLatestSeq > app.HubAppliedSeq;
                var accent = !configured
                    ? Color.FromRgb(0x6B, 0x72, 0x80)
                    : (app.IsHubConnected ? (isCatchingUp ? Color.FromRgb(0x00, 0x7A, 0xFF) : Color.FromRgb(0x22, 0xC5, 0x5E)) : Color.FromRgb(0xF5, 0x9E, 0x0B));

                var sumRow = new DockPanel();
                var iconBox = new Border
                {
                    Width = 32,
                    Height = 32,
                    CornerRadius = new CornerRadius(9),
                    Background = UiHelpers.FrozenBrush(Color.FromArgb(0x24, accent.R, accent.G, accent.B)),
                    Margin = new Thickness(0, 0, 10, 0),
                    VerticalAlignment = VerticalAlignment.Top,
                    Child = new LucideIcon { Glyph = configured ? "Cloud" : "CloudOff", Size = 15, StrokeThickness = 2.0, IconBrush = UiHelpers.FrozenBrush(accent) }
                };
                DockPanel.SetDock(iconBox, Dock.Left);
                sumRow.Children.Add(iconBox);

                var info = new StackPanel();
                var headRow = new DockPanel();
                if (configured)
                {
                    var sp = SmallPill(spaceTitle, dark ? Color.FromArgb(0x22, 0xFF, 0xFF, 0xFF) : Color.FromArgb(0x14, 0x00, 0x00, 0x00),
                        dark ? Color.FromRgb(0xD4, 0xD4, 0xD4) : Color.FromRgb(0x52, 0x52, 0x52));
                    DockPanel.SetDock(sp, Dock.Right);
                    headRow.Children.Add(sp);
                }
                headRow.Children.Add(new TextBlock
                {
                    Text = !configured
                        ? "未启用云端同步"
                        : (!app.IsHubConnected ? "正在等待重连…" : (isCatchingUp ? "正在同步云端变更…" : "云端已同步")),
                    FontSize = 13,
                    FontWeight = FontWeights.SemiBold
                });
                info.Children.Add(headRow);

                if (configured)
                {
                    var ver = app.HubServerVersion?.Trim();
                    var verLabel = string.IsNullOrWhiteSpace(ver)
                        ? (app.IsHubConnected ? "服务端版本未知 · 建议更新镜像" : "连接后读取服务端版本")
                        : (ver.StartsWith("v", StringComparison.OrdinalIgnoreCase) ? $"服务端 {ver}" : $"服务端 v{ver}");
                    info.Children.Add(new TextBlock { Text = verLabel, FontSize = 11, Foreground = UiHelpers.SecondaryTextBrush(dark), Margin = new Thickness(0, 3, 0, 5) });

                    var url = app.CurrentSettings.HubUrl ?? string.Empty;
                    var isCopied = string.Equals(copiedChip, url, StringComparison.Ordinal);
                    info.Children.Add(BuildCopyChip(url, isCopied ? "已复制云端地址" : url, isCopied, dark, async () =>
                    {
                        try { System.Windows.Clipboard.SetText(url); } catch { }
                        copiedChip = url;
                        RenderBody();
                        try { await Task.Delay(1400, popup.ClosedToken); }
                        catch (OperationCanceledException) { return; }
                        if (copiedChip == url && popup.IsVisible) { copiedChip = null; RenderBody(); }
                    }));
                }
                else
                {
                    info.Children.Add(new TextBlock
                    {
                        Text = "纯局域网模式下无需配置；开启后支持跨公网加密同步与离线中转。",
                        FontSize = 11,
                        Foreground = UiHelpers.SecondaryTextBrush(dark),
                        TextWrapping = TextWrapping.Wrap,
                        Margin = new Thickness(0, 3, 0, 8)
                    });
                    var goBtn = AccentPillButton("前往同步设置");
                    goBtn.HorizontalAlignment = HorizontalAlignment.Left;
                    goBtn.Click += (_, _) => { popup.Close(); app.ShowSettings(4); };
                    info.Children.Add(goBtn);
                }
                sumRow.Children.Add(info);
                bodyHost.Children.Add(new Border
                {
                    CornerRadius = new CornerRadius(10),
                    Background = CardTint(dark, strong: true),
                    Padding = new Thickness(10, 9, 10, 9),
                    Margin = new Thickness(0, 0, 0, 8),
                    Child = sumRow
                });

                // 云端存储配额卡（1:1 对齐 macOS CloudQuotaCardView）
                if (hubStatus is { } st)
                {
                    var ratio = st.MaxBytes > 0 ? Math.Clamp((double)st.UsedBytes / st.MaxBytes, 0, 1) : 0;
                    var pct = (int)Math.Round(ratio * 100);
                    var limitBytes = st.MaxBytes > 0 ? UiHelpers.FormatBytes(st.MaxBytes) : "不限";
                    var limitItems = st.MaxItems > 0 ? $"{st.MaxItems}" : "不限";
                    var retText = st.RetentionDays > 0 ? $"保留 {st.RetentionDays} 天" : "永久保留";
                    var barColor = ratio >= 0.9 ? Color.FromRgb(0xEF, 0x44, 0x44)
                        : ratio >= 0.75 ? Color.FromRgb(0xF5, 0x9E, 0x0B)
                        : Color.FromRgb(0x00, 0x7A, 0xFF);

                    var qStack = new StackPanel();
                    var qTop = new DockPanel { Margin = new Thickness(0, 0, 0, 6) };
                    var qPct = new TextBlock
                    {
                        Text = $"{pct}%",
                        FontSize = 11,
                        FontFamily = UiHelpers.MonoFontFamily,
                        FontWeight = FontWeights.Medium,
                        Foreground = UiHelpers.SecondaryTextBrush(dark),
                        VerticalAlignment = VerticalAlignment.Center
                    };
                    DockPanel.SetDock(qPct, Dock.Right);
                    qTop.Children.Add(qPct);
                    qTop.Children.Add(new TextBlock { Text = "云端存储", FontSize = 12, FontWeight = FontWeights.Medium, VerticalAlignment = VerticalAlignment.Center });
                    qStack.Children.Add(qTop);

                    qStack.Children.Add(BuildRatioBar(ratio, barColor, height: 4));
                    qStack.Children.Add(new TextBlock
                    {
                        Text = $"已用 {UiHelpers.FormatBytes(st.UsedBytes)} / {limitBytes} · 记录 {st.ItemCount}/{limitItems} · 附件 {st.BlobCount} · {retText}",
                        FontSize = 11,
                        Foreground = UiHelpers.SecondaryTextBrush(dark),
                        TextWrapping = TextWrapping.Wrap,
                        Margin = new Thickness(0, 6, 0, 0)
                    });
                    bodyHost.Children.Add(new Border
                    {
                        CornerRadius = new CornerRadius(10),
                        Background = CardTint(dark, strong: false),
                        Padding = new Thickness(10, 9, 10, 9),
                        Margin = new Thickness(0, 0, 0, 6),
                        Child = qStack
                    });
                }
                else if (configured && string.IsNullOrWhiteSpace(summaryError))
                {
                    bodyHost.Children.Add(new Border
                    {
                        CornerRadius = new CornerRadius(10),
                        Background = CardTint(dark, strong: false),
                        Padding = new Thickness(10, 9, 10, 9),
                        Margin = new Thickness(0, 0, 0, 6),
                        MinHeight = 62,
                        Child = new TextBlock
                        {
                            Text = "正在读取云端空间配额…",
                            FontSize = 12,
                            Foreground = UiHelpers.SecondaryTextBrush(dark),
                            VerticalAlignment = VerticalAlignment.Center
                        }
                    });
                }

                if (!string.IsNullOrWhiteSpace(summaryError))
                {
                    bodyHost.Children.Add(new TextBlock
                    {
                        Text = summaryError,
                        FontSize = 11,
                        Foreground = UiHelpers.FrozenBrush(Color.FromRgb(0xEF, 0x44, 0x44)),
                        TextWrapping = TextWrapping.Wrap,
                        Margin = new Thickness(2, 4, 2, 0)
                    });
                }
                return;
            }

            if (activeTab == 1)
            {
                if (loadingSummary && devices.Count == 0)
                {
                    bodyHost.Children.Add(new TextBlock { Text = "正在加载云端设备…", FontSize = 12, Foreground = UiHelpers.SecondaryTextBrush(dark), Margin = new Thickness(4, 10, 4, 10) });
                    return;
                }
                if (devices.Count == 0)
                {
                    bodyHost.Children.Add(new TextBlock { Text = "暂无已登记的云端设备。", FontSize = 12, Foreground = UiHelpers.SecondaryTextBrush(dark), HorizontalAlignment = HorizontalAlignment.Center, Margin = new Thickness(0, 14, 0, 14) });
                    return;
                }
                var listStack = new StackPanel();
                foreach (var d in devices)
                {
                    var isSelf = string.Equals(d.DeviceId, app.Identity.DeviceId, StringComparison.OrdinalIgnoreCase);
                    var accent = d.Online ? Color.FromRgb(0x22, 0xC5, 0x5E) : Color.FromRgb(0x6B, 0x72, 0x80);
                    var row = new DockPanel();
                    var iconBox = new Border
                    {
                        Width = 26,
                        Height = 26,
                        CornerRadius = new CornerRadius(7),
                        Background = UiHelpers.FrozenBrush(Color.FromArgb(0x22, accent.R, accent.G, accent.B)),
                        Margin = new Thickness(0, 0, 8, 0),
                        Child = new LucideIcon { Glyph = PlatformGlyph(d.Platform), Size = 13, StrokeThickness = 1.9, IconBrush = UiHelpers.FrozenBrush(accent) }
                    };
                    DockPanel.SetDock(iconBox, Dock.Left);
                    var badge = SmallPill(d.Online ? "在线" : "离线", Color.FromArgb(0x20, accent.R, accent.G, accent.B),
                        d.Online ? Color.FromRgb(0x16, 0xA3, 0x4A) : Color.FromRgb(0x6B, 0x72, 0x80));
                    DockPanel.SetDock(badge, Dock.Right);
                    row.Children.Add(badge);
                    row.Children.Add(iconBox);

                    var info = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
                    var nameRow = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
                    nameRow.Children.Add(new TextBlock { Text = d.DeviceName, FontSize = 12, FontWeight = FontWeights.Medium, TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center });
                    if (isSelf)
                    {
                        var selfPill = SmallPill("本机", Color.FromArgb(0x24, 0x00, 0x7A, 0xFF), Color.FromRgb(0x00, 0x7A, 0xFF));
                        selfPill.Margin = new Thickness(5, 0, 0, 0);
                        nameRow.Children.Add(selfPill);
                    }
                    info.Children.Add(nameRow);
                    var ver = string.IsNullOrWhiteSpace(d.AppVersion) ? "" : $" · {(d.AppVersion.StartsWith("v", StringComparison.OrdinalIgnoreCase) ? d.AppVersion : "v" + d.AppVersion)}";
                    info.Children.Add(new TextBlock { Text = $"{FormatPlatform(d.Platform)}{ver} · {FormatRelativeTime(d.LastSeenAt)}", FontSize = 11, Foreground = UiHelpers.SecondaryTextBrush(dark) });
                    row.Children.Add(info);

                    listStack.Children.Add(new Border
                    {
                        CornerRadius = new CornerRadius(9),
                        Background = CardTint(dark, strong: false),
                        Padding = new Thickness(9, 7, 9, 7),
                        Margin = new Thickness(0, 0, 0, 6),
                        Child = row
                    });
                }
                bodyHost.Children.Add(new ScrollViewer { MaxHeight = 250, VerticalScrollBarVisibility = ScrollBarVisibility.Auto, Content = listStack });
                return;
            }

            // Tab 2: 端到端加密只读记录（按需加载，不驻留静态缓存）
            bodyHost.Children.Add(new TextBlock
            {
                Text = $"共 {(totalRecords > 0 ? totalRecords : (hubStatus?.ItemCount ?? records.Count))} 条云端记录（端到端加密只读视图）",
                FontSize = 11,
                Foreground = UiHelpers.SecondaryTextBrush(dark),
                Margin = new Thickness(2, 0, 2, 6)
            });
            if (loadingRecords && records.Count == 0)
            {
                bodyHost.Children.Add(new TextBlock { Text = "正在端到端解密云端记录…", FontSize = 12, Foreground = UiHelpers.SecondaryTextBrush(dark), Margin = new Thickness(4, 10, 4, 10) });
                return;
            }
            if (!string.IsNullOrWhiteSpace(recordsError) && records.Count == 0)
            {
                bodyHost.Children.Add(new TextBlock
                {
                    Text = recordsError,
                    FontSize = 11,
                    Foreground = UiHelpers.FrozenBrush(Color.FromRgb(0xEF, 0x44, 0x44)),
                    TextWrapping = TextWrapping.Wrap,
                    Margin = new Thickness(2, 6, 2, 6)
                });
                return;
            }
            if (records.Count == 0)
            {
                bodyHost.Children.Add(new TextBlock { Text = "云端暂无剪贴板记录。", FontSize = 12, Foreground = UiHelpers.SecondaryTextBrush(dark), HorizontalAlignment = HorizontalAlignment.Center, Margin = new Thickness(0, 14, 0, 14) });
                return;
            }

            var recStack = new StackPanel();
            foreach (var rec in records)
            {
                var cardStack = new StackPanel();
                var top = new DockPanel { Margin = new Thickness(0, 0, 0, 5) };
                var meta = new TextBlock { Text = $"#{rec.Seq} · {rec.ContentDeviceName} · {FormatRelativeTime(rec.CreatedAt)}", FontSize = 11, Foreground = UiHelpers.SecondaryTextBrush(dark), VerticalAlignment = VerticalAlignment.Center };
                DockPanel.SetDock(meta, Dock.Right);
                top.Children.Add(meta);
                var (kindLbl, kindTint) = rec.Kind switch
                {
                    "image" => ("图片", Color.FromRgb(0x0E, 0xA5, 0xE9)),
                    "files" => ("文件", Color.FromRgb(0xF5, 0x9E, 0x0B)),
                    _ => rec.SubKind switch
                    {
                        "html" => ("富文本", Color.FromRgb(0x8B, 0x5C, 0xF6)),
                        "rtf" => ("RTF", Color.FromRgb(0x8B, 0x5C, 0xF6)),
                        "url" => ("链接", Color.FromRgb(0x16, 0xA3, 0x4A)),
                        _ => ("文本", Color.FromRgb(0x16, 0xA3, 0x4A))
                    }
                };
                var pills = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
                pills.Children.Add(SmallPill(kindLbl, Color.FromArgb(0x24, kindTint.R, kindTint.G, kindTint.B), kindTint));
                if (rec.IsFavorite)
                {
                    pills.Children.Add(new LucideIcon { Glyph = "Star", Size = 11, StrokeThickness = 2.0, Filled = true, IconBrush = UiHelpers.FrozenBrush(Color.FromRgb(0xF5, 0x9E, 0x0B)), Margin = new Thickness(5, 0, 0, 0), VerticalAlignment = VerticalAlignment.Center });
                }
                if (rec.IsPinned)
                {
                    pills.Children.Add(new LucideIcon { Glyph = "Pin", Size = 11, StrokeThickness = 2.0, IconBrush = UiHelpers.FrozenBrush(Color.FromRgb(0x16, 0x77, 0xFF)), Margin = new Thickness(4, 0, 0, 0), VerticalAlignment = VerticalAlignment.Center });
                }
                if (rec.IsSensitive)
                {
                    var sp = SmallPill("敏感", Color.FromArgb(0x22, 0xEF, 0x44, 0x44), Color.FromRgb(0xDC, 0x26, 0x26));
                    sp.Margin = new Thickness(4, 0, 0, 0);
                    pills.Children.Add(sp);
                }
                top.Children.Add(pills);
                cardStack.Children.Add(top);

                var isRedacted = rec.IsSensitive && app.CurrentSettings.RedactSecrets;
                var bodyText = isRedacted
                    ? "•••••• 敏感内容已脱敏"
                    : (!string.IsNullOrWhiteSpace(rec.Summary) ? rec.Summary : (rec.FileName ?? rec.Content));
                if (bodyText.Length > 140) bodyText = bodyText[..140] + "…";

                if (rec.Kind == "image" && !isRedacted)
                {
                    var imgRow = new DockPanel();
                    var thumbHost = new Border
                    {
                        Width = 48,
                        Height = 48,
                        CornerRadius = new CornerRadius(6),
                        ClipToBounds = true,
                        Background = UiHelpers.FrozenBrush(dark ? Color.FromArgb(0x16, 0xFF, 0xFF, 0xFF) : Color.FromArgb(0x0D, 0x00, 0x00, 0x00)),
                        Margin = new Thickness(0, 0, 8, 0),
                        Child = new LucideIcon { Glyph = "Image", Size = 16, StrokeThickness = 1.8, IconBrush = UiHelpers.SecondaryTextBrush(dark) }
                    };
                    if (!string.IsNullOrWhiteSpace(rec.ImageBlobId) && previewThumbs.TryGetValue(rec.ImageBlobId, out var cachedBmp))
                    {
                        if (cachedBmp is not null)
                            thumbHost.Child = new Image { Source = cachedBmp, Stretch = Stretch.UniformToFill };
                    }
                    else if (!string.IsNullOrWhiteSpace(rec.ImageBlobId) && rec.ImageBlobAvailable)
                    {
                        if (!activeThumbHosts.TryGetValue(rec.ImageBlobId, out var hosts))
                        {
                            hosts = [];
                            activeThumbHosts[rec.ImageBlobId] = hosts;
                        }
                        hosts.Add(thumbHost);
                        _ = EnsureCloudThumbnailAsync(rec);
                    }
                    DockPanel.SetDock(thumbHost, Dock.Left);
                    imgRow.Children.Add(thumbHost);

                    var imgInfo = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
                    imgInfo.Children.Add(new TextBlock { Text = bodyText, FontSize = 12, TextWrapping = TextWrapping.Wrap, LineHeight = 17, MaxHeight = 36, TextTrimming = TextTrimming.CharacterEllipsis });
                    if (rec.SizeBytes > 0)
                    {
                        imgInfo.Children.Add(new TextBlock
                        {
                            Text = UiHelpers.FormatBytes(rec.SizeBytes),
                            FontSize = 11,
                            FontFamily = UiHelpers.MonoFontFamily,
                            Foreground = UiHelpers.SecondaryTextBrush(dark),
                            Margin = new Thickness(0, 2, 0, 0)
                        });
                    }
                    imgRow.Children.Add(imgInfo);
                    cardStack.Children.Add(imgRow);
                }
                else
                {
                    cardStack.Children.Add(new TextBlock
                    {
                        Text = bodyText,
                        FontSize = 12,
                        Foreground = isRedacted ? UiHelpers.SecondaryTextBrush(dark) : UiHelpers.PrimaryTextBrush(dark),
                        TextWrapping = TextWrapping.Wrap,
                        LineHeight = 18
                    });
                }

                recStack.Children.Add(new Border
                {
                    CornerRadius = new CornerRadius(9),
                    Background = CardTint(dark, strong: false),
                    Padding = new Thickness(9, 7, 9, 7),
                    Margin = new Thickness(0, 0, 0, 6),
                    Child = cardStack
                });
            }

            if (nextBeforeSeq is not null)
            {
                var moreBtn = SubtlePillButton("加载更多记录");
                moreBtn.HorizontalAlignment = HorizontalAlignment.Center;
                moreBtn.Margin = new Thickness(0, 4, 0, 4);
                moreBtn.Click += async (_, _) => await LoadRecordsAsync(reset: false);
                recStack.Children.Add(moreBtn);
            }
            if (!string.IsNullOrWhiteSpace(recordsError))
            {
                recStack.Children.Add(new TextBlock
                {
                    Text = recordsError,
                    FontSize = 11,
                    Foreground = UiHelpers.FrozenBrush(Color.FromRgb(0xEF, 0x44, 0x44)),
                    TextWrapping = TextWrapping.Wrap,
                    Margin = new Thickness(2, 4, 2, 0)
                });
            }
            bodyHost.Children.Add(new ScrollViewer { MaxHeight = 250, VerticalScrollBarVisibility = ScrollBarVisibility.Auto, Content = recStack });
        }

        async Task LoadSummaryAsync()
        {
            if (!configured || loadingSummary || popup.ClosedToken.IsCancellationRequested) return;
            loadingSummary = true;
            summaryError = null;
            UpdateRefreshButtonState();
            var ct = popup.ClosedToken;
            try
            {
                var state = await app.GetSyncStateAsync(ct);
                spaceTitle = string.IsNullOrWhiteSpace(state.SpaceName) ? "我的同步空间" : state.SpaceName;
                var devResp = await app.ListHubDevicesAsync(ct);
                hubStatus = devResp.HubStatus ?? hubStatus;
                devices = devResp.Devices ?? [];
                if (hubStatus is not null && !recordsLoaded)
                    totalRecords = hubStatus.ItemCount;
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested)
            {
                return;
            }
            catch (Exception ex)
            {
                summaryError = "刷新云端状态失败：" + ex.Message;
            }
            finally
            {
                loadingSummary = false;
                if (!ct.IsCancellationRequested)
                {
                    UpdateRefreshButtonState();
                    RenderTabs();
                    RenderBody();
                    popup.MarkInitialContentReady();
                }
            }
        }

        async Task LoadRecordsAsync(bool reset)
        {
            if (!configured || loadingRecords || popup.ClosedToken.IsCancellationRequested) return;
            loadingRecords = true;
            recordsError = null;
            UpdateRefreshButtonState();
            if (reset && records.Count == 0 && activeTab == 2)
                RenderBody();
            var ct = popup.ClosedToken;
            try
            {
                var page = await app.FetchDecryptedCloudRecordsAsync(reset ? null : nextBeforeSeq, 20, ct);
                hubStatus = page.HubStatus ?? hubStatus;
                totalRecords = page.Total;
                if (reset) records = [.. page.Records];
                else records.AddRange(page.Records);
                nextBeforeSeq = page.HasMore ? page.NextBeforeSeq : null;
                recordsLoaded = true;
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested)
            {
                return;
            }
            catch (Exception ex)
            {
                recordsError = "读取云端记录失败：" + ex.Message;
            }
            finally
            {
                loadingRecords = false;
                if (!ct.IsCancellationRequested)
                {
                    UpdateRefreshButtonState();
                    RenderTabs();
                    RenderBody();
                }
            }
        }

        async Task RefreshCurrentAsync()
        {
            foreach (var failedKey in previewThumbs.Where(kv => kv.Value is null).Select(kv => kv.Key).ToArray())
                previewThumbs.Remove(failedKey);
            await LoadSummaryAsync();
            if (!popup.ClosedToken.IsCancellationRequested && (activeTab == 2 || recordsLoaded))
                await LoadRecordsAsync(reset: true);
        }

        reconnectBtn.Click += async (_, _) =>
        {
            app.ReconnectHubOnly();
            try { await Task.Delay(350, popup.ClosedToken); }
            catch (OperationCanceledException) { return; }
            await RefreshCurrentAsync();
        };
        refreshBtn.Click += async (_, _) => await RefreshCurrentAsync();
        openFullBtn.Click += (_, _) => { popup.Close(); app.ShowCloudStatus(); };
        settingsBtn.Click += (_, _) => { popup.Close(); app.ShowSettings(4); };

        RenderTabs();
        RenderBody();
        if (configured) popup.Loaded += async (_, _) => await LoadSummaryAsync();
        return popup;
    }

    public static DockGlassPopupWindow CreateTransfersPopover(App app, DockWindow owner)
    {
        var dark = WindowMaterialService.IsDarkMode();
        var root = new StackPanel();

        // 顶栏：标题 + 进行中/失败计数胶囊 + 全部重试 / 清除 / 完整列表
        var header = new DockPanel { Margin = new Thickness(0, 0, 0, 10) };
        var rightActions = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        var retryAllBtn = SubtleLinkButton("全部重试");
        retryAllBtn.Visibility = Visibility.Collapsed;
        var clearBtn = SubtleLinkButton("清除");
        clearBtn.ToolTip = "清除已完成与失败记录";
        clearBtn.Visibility = Visibility.Collapsed;
        clearBtn.Margin = new Thickness(6, 0, 0, 0);
        rightActions.Children.Add(retryAllBtn);
        rightActions.Children.Add(clearBtn);
        DockPanel.SetDock(rightActions, Dock.Right);
        header.Children.Add(rightActions);

        var titleCluster = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        titleCluster.Children.Add(new TextBlock { Text = "传输中心", FontSize = 14, FontWeight = FontWeights.SemiBold, VerticalAlignment = VerticalAlignment.Center });
        var activeCountBadge = SmallPill("", Color.FromArgb(0x24, 0x16, 0x77, 0xFF), Color.FromRgb(0x16, 0x77, 0xFF));
        activeCountBadge.Margin = new Thickness(6, 0, 0, 0);
        activeCountBadge.Visibility = Visibility.Collapsed;
        var failedCountBadge = SmallPill("", Color.FromArgb(0x24, 0xFF, 0x4D, 0x4F), Color.FromRgb(0xFF, 0x4D, 0x4F));
        failedCountBadge.Margin = new Thickness(5, 0, 0, 0);
        failedCountBadge.Visibility = Visibility.Collapsed;
        titleCluster.Children.Add(activeCountBadge);
        titleCluster.Children.Add(failedCountBadge);
        header.Children.Add(titleCluster);
        root.Children.Add(header);

        var listStack = new StackPanel();
        var scroll = new ScrollViewer
        {
            MaxHeight = 310,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            Content = listStack
        };
        root.Children.Add(scroll);

        var popup = new DockGlassPopupWindow(owner, root, width: 344, maxHeight: 440);

        void Render()
        {
            listStack.Children.Clear();
            var rows = app.SnapshotTransfers();
            var activeTasks = rows.Where(t => t.State is "running" or "pending").ToArray();
            var failedTasks = rows.Where(t => t.State == "failed").ToArray();
            var completedTasks = rows.Where(t => t.State == "completed").ToArray();

            var cloudConfigured = app.CurrentSettings.EffectiveHubEnabled;
            var isCatchingUp = cloudConfigured && app.IsHubConnected && app.HubLatestSeq > app.HubAppliedSeq;

            activeCountBadge.Visibility = activeTasks.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
            if (activeCountBadge.Child is TextBlock acTb) acTb.Text = activeTasks.Length.ToString();
            failedCountBadge.Visibility = failedTasks.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
            if (failedCountBadge.Child is TextBlock fcTb) fcTb.Text = $"失败 {failedTasks.Length}";
            retryAllBtn.Visibility = failedTasks.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
            clearBtn.Visibility = (completedTasks.Length > 0 || failedTasks.Length > 0) ? Visibility.Visible : Visibility.Collapsed;

            if (isCatchingUp)
            {
                var ratio = Math.Clamp((double)app.HubAppliedSeq / Math.Max(1, app.HubLatestSeq), 0, 1);
                var catchStack = new StackPanel();
                var top = new DockPanel { Margin = new Thickness(0, 0, 0, 6) };
                var seqTxt = new TextBlock { Text = $"{app.HubAppliedSeq} / {app.HubLatestSeq}", FontSize = 11, FontFamily = UiHelpers.MonoFontFamily, Foreground = UiHelpers.SecondaryTextBrush(dark) };
                DockPanel.SetDock(seqTxt, Dock.Right);
                top.Children.Add(seqTxt);
                var left = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
                left.Children.Add(new LucideIcon { Glyph = "History", Size = 12, StrokeThickness = 2.0, IconBrush = UiHelpers.FrozenBrush(Color.FromRgb(0x16, 0x77, 0xFF)), Margin = new Thickness(0, 0, 6, 0) });
                left.Children.Add(new TextBlock { Text = "正在补齐离线记录", FontSize = 11.5, FontWeight = FontWeights.Medium });
                top.Children.Add(left);
                catchStack.Children.Add(top);
                catchStack.Children.Add(BuildRatioBar(ratio, Color.FromRgb(0x16, 0x77, 0xFF), height: 4));

                listStack.Children.Add(new Border
                {
                    CornerRadius = new CornerRadius(9),
                    Background = UiHelpers.FrozenBrush(Color.FromArgb(0x18, 0x16, 0x77, 0xFF)),
                    Padding = new Thickness(10, 8, 10, 8),
                    Margin = new Thickness(0, 0, 0, 8),
                    Child = catchStack
                });
            }

            if (!isCatchingUp && rows.Count == 0)
            {
                var empty = new StackPanel { HorizontalAlignment = HorizontalAlignment.Center, Margin = new Thickness(8, 16, 8, 16) };
                empty.Children.Add(new Border
                {
                    Width = 34,
                    Height = 34,
                    CornerRadius = new CornerRadius(17),
                    Background = CardTint(dark, strong: true),
                    HorizontalAlignment = HorizontalAlignment.Center,
                    Margin = new Thickness(0, 0, 0, 8),
                    Child = new LucideIcon { Glyph = "ArrowUpDown", Size = 15, StrokeThickness = 1.9, IconBrush = UiHelpers.FrozenBrush(Color.FromRgb(0x8E, 0x8E, 0x93)) }
                });
                empty.Children.Add(new TextBlock { Text = "暂无文件传输", FontSize = 13, FontWeight = FontWeights.Medium, HorizontalAlignment = HorizontalAlignment.Center });
                empty.Children.Add(new TextBlock { Text = "大文件与超 512 KB 图片的同步进度会显示在这里", FontSize = 11, Foreground = UiHelpers.SecondaryTextBrush(dark), TextAlignment = TextAlignment.Center, TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 3, 0, 0) });
                listStack.Children.Add(empty);
                return;
            }

            void AddSection(string title, LiveTransferState[] items)
            {
                if (items.Length == 0) return;
                var secHeader = new DockPanel { Margin = new Thickness(2, 2, 2, 5) };
                var cnt = new TextBlock { Text = items.Length.ToString(), FontSize = 11, FontFamily = UiHelpers.MonoFontFamily, Foreground = UiHelpers.MutedTextBrush(dark) };
                DockPanel.SetDock(cnt, Dock.Right);
                secHeader.Children.Add(cnt);
                secHeader.Children.Add(new TextBlock { Text = title, FontSize = 11, FontWeight = FontWeights.Medium, Foreground = UiHelpers.SecondaryTextBrush(dark) });
                listStack.Children.Add(secHeader);

                foreach (var t in items.Take(10))
                {
                    var isActive = t.State is "running" or "pending";
                    var isFailed = t.State == "failed";
                    var tint = isFailed
                        ? Color.FromRgb(0xFF, 0x4D, 0x4F)
                        : (isActive ? Color.FromRgb(0x16, 0x77, 0xFF) : Color.FromRgb(0x52, 0xC4, 0x1A));

                    var cardStack = new StackPanel();
                    var row = new DockPanel();
                    var iconBox = new Border
                    {
                        Width = 26,
                        Height = 26,
                        CornerRadius = new CornerRadius(7),
                        Background = UiHelpers.FrozenBrush(Color.FromArgb(0x22, tint.R, tint.G, tint.B)),
                        Margin = new Thickness(0, 0, 8, 0),
                        Child = new LucideIcon
                        {
                            Glyph = isFailed ? "AlertTriangle" : (t.Direction == "upload" ? "ArrowUp" : "ArrowDown"),
                            Size = 12,
                            StrokeThickness = 2.0,
                            IconBrush = UiHelpers.FrozenBrush(tint)
                        }
                    };
                    DockPanel.SetDock(iconBox, Dock.Left);

                    if (isActive)
                    {
                        var cancelBtn = SubtleLinkButton("取消");
                        cancelBtn.Foreground = UiHelpers.FrozenBrush(dark ? Color.FromRgb(0xA3, 0xA3, 0xA3) : Color.FromRgb(0x6B, 0x72, 0x80));
                        cancelBtn.Click += async (_, e) =>
                        {
                            e.Handled = true;
                            try { await app.CancelTransferAsync(t.SyncKey); Render(); } catch { }
                        };
                        DockPanel.SetDock(cancelBtn, Dock.Right);
                        row.Children.Add(cancelBtn);
                    }
                    else if (isFailed)
                    {
                        var retryBtn = new Button
                        {
                            Content = "重试",
                            FontSize = 11,
                            FontWeight = FontWeights.Medium,
                            Foreground = UiHelpers.FrozenBrush(Color.FromRgb(0x16, 0x77, 0xFF)),
                            Background = UiHelpers.FrozenBrush(Color.FromArgb(0x20, 0x16, 0x77, 0xFF)),
                            BorderThickness = new Thickness(0),
                            Padding = new Thickness(7, 2.5, 7, 2.5),
                            Cursor = Cursors.Hand,
                            Template = PlainButtonTemplate(6)
                        };
                        retryBtn.Click += async (_, e) =>
                        {
                            e.Handled = true;
                            try
                            {
                                if (t.Direction == "download")
                                    await app.RequestRemoteFileWithPromptAsync(owner, t.SyncKey, "files", t.PlaintextBytes);
                                else
                                    await app.RequestManualSyncAsync(t.SyncKey, t.SourceKind == "hub" ? "hub" : "lan");
                                Render();
                            }
                            catch { }
                        };
                        DockPanel.SetDock(retryBtn, Dock.Right);
                        row.Children.Add(retryBtn);
                    }

                    row.Children.Add(iconBox);

                    var route = t.SourceKind == "lan" ? "局域网" : "云端";
                    var dir = t.Direction == "download" ? "下载" : "上传";
                    var totalStr = t.PlaintextBytes > 0 ? UiHelpers.FormatBytes(t.PlaintextBytes) : "未知大小";
                    var doneBytes = t.PlaintextBytes > 0 ? (long)Math.Round(t.PlaintextBytes * Math.Clamp(t.Progress, 0, 1)) : 0;
                    var pct = (int)Math.Round(Math.Clamp(t.Progress, 0, 1) * 100);
                    var speed = t.FormattedSpeed();

                    var info = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
                    info.Children.Add(new TextBlock
                    {
                        Text = $"{route}{dir} · {(t.PlaintextBytes > 0 ? totalStr : t.SyncKey[..Math.Min(8, t.SyncKey.Length)])}",
                        FontSize = 12,
                        FontWeight = FontWeights.Medium,
                        TextTrimming = TextTrimming.CharacterEllipsis
                    });

                    var subText = isFailed && !string.IsNullOrWhiteSpace(t.LastError)
                        ? t.LastError
                        : isActive
                            ? $"{UiHelpers.FormatBytes(doneBytes)} / {totalStr} · {pct}%{(speed is not null ? " · " + speed : "")}"
                            : $"{route}{dir}完成 · {totalStr}";
                    info.Children.Add(new TextBlock
                    {
                        Text = subText,
                        FontSize = 11,
                        Foreground = isFailed ? UiHelpers.FrozenBrush(Color.FromRgb(0xFF, 0x4D, 0x4F)) : UiHelpers.SecondaryTextBrush(dark),
                        TextTrimming = TextTrimming.CharacterEllipsis
                    });
                    row.Children.Add(info);
                    cardStack.Children.Add(row);

                    if (isActive)
                    {
                        var bar = BuildRatioBar(Math.Clamp(t.Progress, 0.02, 1.0), Color.FromRgb(0x16, 0x77, 0xFF), height: 3.5);
                        bar.Margin = new Thickness(0, 6, 0, 0);
                        cardStack.Children.Add(bar);
                    }

                    var taskCard = new Border
                    {
                        CornerRadius = new CornerRadius(9),
                        Background = CardTint(dark, strong: false),
                        Padding = new Thickness(9, 7, 9, 7),
                        Margin = new Thickness(0, 0, 0, 6),
                        Cursor = Cursors.Hand,
                        ToolTip = "点击定位到对应剪贴板卡片",
                        Child = cardStack
                    };
                    var syncKey = t.SyncKey;
                    taskCard.MouseLeftButtonUp += (_, _) =>
                    {
                        if (owner.SelectItemBySyncKey(syncKey))
                            popup.Close();
                    };
                    listStack.Children.Add(taskCard);
                }
            }

            AddSection("进行中", activeTasks);
            AddSection("传输失败", failedTasks);
            AddSection("最近完成", completedTasks);
        }

        var timer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(250) };
        timer.Tick += (_, _) => { timer.Stop(); if (popup.IsVisible) Render(); };
        void OnUpdated() { if (popup.IsVisible && !timer.IsEnabled) timer.Start(); }

        app.TransfersUpdated += OnUpdated;
        popup.Closed += (_, _) => { timer.Stop(); app.TransfersUpdated -= OnUpdated; };
        retryAllBtn.Click += async (_, _) =>
        {
            foreach (var t in app.SnapshotTransfers().Where(x => x.State == "failed"))
            {
                try
                {
                    if (t.Direction == "download")
                        await app.RequestRemoteFileWithPromptAsync(owner, t.SyncKey, "files", t.PlaintextBytes);
                    else
                        await app.RequestManualSyncAsync(t.SyncKey, t.SourceKind == "hub" ? "hub" : "lan");
                }
                catch { }
            }
            Render();
        };
        clearBtn.Click += (_, _) => { app.ClearFinishedTransfers(); Render(); };
        Render();
        return popup;
    }

    public static DockGlassPopupWindow CreateNewGroupPopover(
        DockWindow owner,
        Func<string, string, Task> onCreate,
        Action onManageAll)
    {
        var selectedColor = GroupPalette[0];
        var root = new StackPanel();

        var header = new DockPanel { Margin = new Thickness(0, 0, 0, 10) };
        var title = new TextBlock { Text = "新建分组", FontSize = 14, FontWeight = FontWeights.SemiBold, VerticalAlignment = VerticalAlignment.Center };
        var manageLink = SubtleLinkButton("管理分组");
        DockPanel.SetDock(manageLink, Dock.Right);
        header.Children.Add(manageLink);
        header.Children.Add(title);
        root.Children.Add(header);

        var nameBox = new TextBox
        {
            Margin = new Thickness(0, 0, 0, 10),
            FontSize = 13,
            Padding = new Thickness(8, 5, 8, 5)
        };
        root.Children.Add(nameBox);

        var swatchRow = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 0, 0, 12) };
        var rings = new List<(string Hex, Border Ring)>();
        foreach (var hex in GroupPalette)
        {
            var color = (Color)ColorConverter.ConvertFromString(hex);
            var ring = new Border
            {
                Width = 24,
                Height = 24,
                CornerRadius = new CornerRadius(12),
                Padding = new Thickness(2),
                Margin = new Thickness(0, 0, 6, 0),
                BorderThickness = new Thickness(2),
                BorderBrush = hex == selectedColor ? UiHelpers.FrozenBrush(color) : Brushes.Transparent,
                Cursor = Cursors.Hand,
                Child = new Ellipse { Fill = UiHelpers.FrozenBrush(color) }
            };
            ring.MouseLeftButtonDown += (_, _) =>
            {
                selectedColor = hex;
                foreach (var (h, r) in rings)
                {
                    var c = (Color)ColorConverter.ConvertFromString(h);
                    r.BorderBrush = h == selectedColor ? UiHelpers.FrozenBrush(c) : Brushes.Transparent;
                }
            };
            rings.Add((hex, ring));
            swatchRow.Children.Add(ring);
        }
        root.Children.Add(swatchRow);

        var footer = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right };
        var cancelBtn = SubtlePillButton("取消");
        var createBtn = AccentPillButton("创建");
        createBtn.Margin = new Thickness(6, 0, 0, 0);
        footer.Children.Add(cancelBtn);
        footer.Children.Add(createBtn);
        root.Children.Add(footer);

        var popup = new DockGlassPopupWindow(owner, root, width: 280, maxHeight: 240);

        async Task SubmitAsync()
        {
            var name = nameBox.Text.Trim();
            if (string.IsNullOrEmpty(name)) return;
            await onCreate(name, selectedColor);
            popup.Close();
        }

        cancelBtn.Click += (_, _) => popup.Close();
        createBtn.Click += async (_, _) => await SubmitAsync();
        manageLink.Click += (_, _) => { popup.Close(); onManageAll(); };
        nameBox.KeyDown += async (_, e) =>
        {
            if (e.Key == Key.Enter) { e.Handled = true; await SubmitAsync(); }
            else if (e.Key == Key.Escape) { e.Handled = true; popup.Close(); }
        };
        popup.Loaded += (_, _) => { nameBox.Focus(); Keyboard.Focus(nameBox); };
        return popup;
    }

    public static DockGlassPopupWindow CreateShortcutPopover(DockWindow owner)
    {
        var dark = WindowMaterialService.IsDarkMode();
        var root = new StackPanel();
        root.Children.Add(new TextBlock
        {
            Text = "快捷键速查",
            FontSize = 14,
            FontWeight = FontWeights.SemiBold,
            Margin = new Thickness(0, 0, 0, 10)
        });

        var cols = new Grid();
        cols.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        cols.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(14) });
        cols.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        var left = BuildShortcutList(dark, [
            ("Ctrl + F", "搜索历史"),
            ("← / →", "切换卡片"),
            ("↑ / ↓", "切换分类"),
            ("Space", "快速预览"),
            ("Ctrl + P", "固定窗口"),
            ("Esc", "关闭 / 隐藏")
        ]);
        var right = BuildShortcutList(dark, [
            ("Enter", "粘贴条目"),
            ("Ctrl + Enter", "纯文本粘贴"),
            ("Ctrl + 1…0", "快贴前十项"),
            ("Ctrl + C / D / T", "复制 / 收藏 / 置顶"),
            ("Ctrl + M / N", "备注 / 新建分组"),
            ("Ctrl + ,", "打开设置")
        ]);
        Grid.SetColumn(left, 0);
        Grid.SetColumn(right, 2);
        cols.Children.Add(left);
        cols.Children.Add(right);
        root.Children.Add(cols);

        return new DockGlassPopupWindow(owner, root, width: 480, maxHeight: 340);
    }

    private static Brush CardTint(bool dark, bool strong) => UiHelpers.FrozenBrush(dark
        ? Color.FromArgb((byte)(strong ? 0x1A : 0x12), 0xFF, 0xFF, 0xFF)
        : Color.FromArgb((byte)(strong ? 0x0C : 0x08), 0x00, 0x00, 0x00));

    private static Border SmallPill(string text, Color bg, Color fg) => new()
    {
        CornerRadius = new CornerRadius(9),
        Background = UiHelpers.FrozenBrush(bg),
        Padding = new Thickness(6, 2, 6, 2),
        VerticalAlignment = VerticalAlignment.Center,
        Child = new TextBlock { Text = text, FontSize = 11, FontWeight = FontWeights.Medium, Foreground = UiHelpers.FrozenBrush(fg) }
    };

    private static Button CircleActionIcon(string glyph, string tooltip, bool dark) => new()
    {
        Width = 26,
        Height = 26,
        Padding = new Thickness(0),
        Margin = new Thickness(2, 0, 0, 0),
        Background = Brushes.Transparent,
        BorderThickness = new Thickness(0),
        Cursor = Cursors.Hand,
        ToolTip = tooltip,
        Content = new LucideIcon
        {
            Glyph = glyph,
            Size = 14,
            StrokeThickness = 1.85,
            IconBrush = UiHelpers.FrozenBrush(dark ? Color.FromRgb(0xD4, 0xD4, 0xD4) : Color.FromRgb(0x52, 0x52, 0x52))
        },
        Template = PlainButtonTemplate(13)
    };

    private static Button BuildCopyChip(string value, string label, bool copied, bool dark, Func<Task> onCopy)
    {
        var fg = copied
            ? UiHelpers.FrozenBrush(Color.FromRgb(0x16, 0xA3, 0x4A))
            : UiHelpers.FrozenBrush(dark ? Color.FromRgb(0xD4, 0xD4, 0xD4) : Color.FromRgb(0x52, 0x52, 0x52));
        var row = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        row.Children.Add(new LucideIcon { Glyph = copied ? "CircleCheck" : "Copy", Size = 10.5, StrokeThickness = 2.0, IconBrush = fg, Margin = new Thickness(0, 0, 4, 0) });
        row.Children.Add(new TextBlock { Text = label, FontFamily = UiHelpers.MonoFontFamily, FontSize = 11, Foreground = fg, MaxWidth = 260, TextTrimming = TextTrimming.CharacterEllipsis });

        var btn = new Button
        {
            HorizontalAlignment = HorizontalAlignment.Left,
            Padding = new Thickness(7, 2.5, 7, 2.5),
            Background = UiHelpers.FrozenBrush(dark ? Color.FromArgb(0x1E, 0xFF, 0xFF, 0xFF) : Color.FromArgb(0x12, 0x00, 0x00, 0x00)),
            BorderThickness = new Thickness(0),
            Cursor = Cursors.Hand,
            ToolTip = $"点击复制：{value}",
            Content = row,
            Template = PlainButtonTemplate(6)
        };
        btn.Click += async (_, _) => await onCopy();
        return btn;
    }

    private static Border BuildRatioBar(double ratio, Color fill, double height)
    {
        var clamped = Math.Clamp(ratio, 0.0, 1.0);
        var grid = new Grid { Height = height };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(Math.Max(0.0001, clamped), GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(Math.Max(0.0001, 1.0 - clamped), GridUnitType.Star) });
        var bar = new Border { CornerRadius = new CornerRadius(height / 2), Background = UiHelpers.FrozenBrush(fill) };
        Grid.SetColumn(bar, 0);
        grid.Children.Add(bar);

        return new Border
        {
            Height = height,
            CornerRadius = new CornerRadius(height / 2),
            Background = UiHelpers.FrozenBrush(Color.FromArgb(0x24, fill.R, fill.G, fill.B)),
            ClipToBounds = true,
            Child = grid
        };
    }

    private static string PlatformGlyph(string? platform) => UiHelpers.PlatformToGlyph(platform ?? string.Empty);

    private static string FormatPlatform(string? platform) => (platform ?? "").ToLowerInvariant() switch
    {
        "macos" => "macOS",
        "windows" => "Windows",
        "android" => "Android",
        _ => string.IsNullOrWhiteSpace(platform) ? "未知系统" : platform
    };

    private static string FormatRelativeTime(string? iso)
    {
        if (string.IsNullOrWhiteSpace(iso)) return "未知";
        if (!DateTimeOffset.TryParse(iso, CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out var dto))
            return iso;
        var span = DateTimeOffset.UtcNow - dto.ToUniversalTime();
        if (span.TotalMinutes < 1) return "刚刚";
        if (span.TotalHours < 1) return $"{(int)span.TotalMinutes} 分钟前";
        if (span.TotalDays < 1) return $"{(int)span.TotalHours} 小时前";
        if (span.TotalDays < 7) return $"{(int)span.TotalDays} 天前";
        return dto.ToLocalTime().ToString("MM-dd HH:mm", CultureInfo.InvariantCulture);
    }

    private static StackPanel BuildShortcutList(bool dark, (string Key, string Desc)[] items)
    {
        var stack = new StackPanel();
        foreach (var (key, desc) in items)
        {
            var row = new DockPanel { Margin = new Thickness(0, 3, 0, 3) };
            var badge = new Border
            {
                CornerRadius = new CornerRadius(5),
                Background = UiHelpers.FrozenBrush(dark ? Color.FromArgb(0x24, 0xFF, 0xFF, 0xFF) : Color.FromArgb(0x16, 0x00, 0x00, 0x00)),
                Padding = new Thickness(7, 2, 7, 2),
                Child = new TextBlock { Text = key, FontFamily = UiHelpers.MonoFontFamily, FontSize = 11, FontWeight = FontWeights.SemiBold }
            };
            DockPanel.SetDock(badge, Dock.Right);
            row.Children.Add(badge);
            row.Children.Add(new TextBlock { Text = desc, FontSize = 12, VerticalAlignment = VerticalAlignment.Center });
            stack.Children.Add(row);
        }
        return stack;
    }

    private static Button SubtleLinkButton(string text)
    {
        var btn = new Button
        {
            Content = text,
            FontSize = 11.5,
            Foreground = UiHelpers.FrozenBrush(Color.FromRgb(0x16, 0x77, 0xFF)),
            Background = Brushes.Transparent,
            BorderThickness = new Thickness(0),
            Padding = new Thickness(4, 2, 4, 2),
            Cursor = Cursors.Hand
        };
        btn.Template = PlainButtonTemplate(6);
        return btn;
    }

    private static Button AccentPillButton(string text)
    {
        var btn = new Button
        {
            Content = text,
            FontSize = 12,
            FontWeight = FontWeights.Medium,
            Foreground = Brushes.White,
            Background = UiHelpers.FrozenBrush(Color.FromRgb(0x00, 0x7A, 0xFF)),
            BorderThickness = new Thickness(0),
            Padding = new Thickness(12, 5, 12, 5),
            Cursor = Cursors.Hand
        };
        btn.Template = PlainButtonTemplate(12);
        return btn;
    }

    private static Button SubtlePillButton(string text)
    {
        var btn = new Button
        {
            Content = text,
            FontSize = 12,
            Background = UiHelpers.FrozenBrush(Color.FromArgb(0x18, 0x80, 0x80, 0x80)),
            BorderThickness = new Thickness(0),
            Padding = new Thickness(11, 5, 11, 5),
            Cursor = Cursors.Hand
        };
        btn.Template = PlainButtonTemplate(12);
        return btn;
    }

    private static ControlTemplate PlainButtonTemplate(double radius)
    {
        var border = new FrameworkElementFactory(typeof(Border));
        border.SetValue(Border.CornerRadiusProperty, new CornerRadius(radius));
        border.SetBinding(Border.BackgroundProperty, new System.Windows.Data.Binding("Background") { RelativeSource = new System.Windows.Data.RelativeSource(System.Windows.Data.RelativeSourceMode.TemplatedParent) });
        border.SetBinding(Border.PaddingProperty, new System.Windows.Data.Binding("Padding") { RelativeSource = new System.Windows.Data.RelativeSource(System.Windows.Data.RelativeSourceMode.TemplatedParent) });

        var presenter = new FrameworkElementFactory(typeof(ContentPresenter));
        presenter.SetValue(ContentPresenter.HorizontalAlignmentProperty, HorizontalAlignment.Center);
        presenter.SetValue(ContentPresenter.VerticalAlignmentProperty, VerticalAlignment.Center);
        border.AppendChild(presenter);

        return new ControlTemplate(typeof(Button)) { VisualTree = border };
    }
}
