using System.Globalization;
using System.IO;
using System.Text;
using System.Text.Json;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Shapes;
using System.Windows.Threading;
using Brush = System.Windows.Media.Brush;
using Color = System.Windows.Media.Color;
using ColorConverter = System.Windows.Media.ColorConverter;
using Cursors = System.Windows.Input.Cursors;
using Point = System.Windows.Point;
using PurePaste.Platform;
using PurePaste.Storage;
using PurePaste.Sync;

namespace PurePaste.Views;

/// <summary>
/// 复用 CompositionGlassHost 的轻量化圆角磨砂浮层窗口：
/// - 贴靠顶栏按钮或卡片正上方自动定位（防出屏裁切）；
/// - 16px GPU 矢量抗锯齿圆角 + 柔和阴影 + 0ms 随 Dock 收起。
/// </summary>
public sealed class DockGlassPopupWindow : Window
{
    private readonly CompositionGlassHost _glassHost;
    private readonly Border _surface;
    private readonly bool _nonActivating;
    private IntPtr _hwnd;

    public DockGlassPopupWindow(Window owner, UIElement body, double width, double maxHeight, bool nonActivating = false)
    {
        Owner = owner;
        WindowStyle = WindowStyle.None;
        AllowsTransparency = false;
        ResizeMode = ResizeMode.NoResize;
        ShowInTaskbar = false;
        Topmost = true;
        ShowActivated = !nonActivating;
        Background = Brushes.Transparent;
        Width = width;
        SizeToContent = SizeToContent.Height;
        MaxHeight = maxHeight;
        _nonActivating = nonActivating;

        var dark = WindowMaterialService.IsDarkMode();
        Foreground = UiHelpers.FrozenBrush(dark ? Color.FromRgb(0xF5, 0xF5, 0xF5) : Color.FromRgb(0x17, 0x17, 0x17));

        _surface = new Border
        {
            CornerRadius = new CornerRadius(16),
            Background = UiHelpers.FrozenBrush(Color.FromArgb(0x01, 0x00, 0x00, 0x00)),
            BorderBrush = UiHelpers.FrozenBrush(dark
                ? Color.FromArgb(0x28, 0xFF, 0xFF, 0xFF)
                : Color.FromArgb(0x88, 0xFF, 0xFF, 0xFF)),
            BorderThickness = new Thickness(1),
            Padding = new Thickness(14, 12, 14, 12),
            Child = body
        };
        Content = _surface;

        _glassHost = new CompositionGlassHost(this, cornerRadius: 16, enableShadow: true, shadowInsetX: 18, shadowInsetTop: 14, shadowInsetBottom: 20);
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
            _glassHost.Attach();
        };
        Closed += (_, _) => _glassHost.Dispose();
    }

    public bool ContainsScreenPoint(int x, int y)
    {
        var h = _hwnd != IntPtr.Zero ? _hwnd : new WindowInteropHelper(this).Handle;
        return h != IntPtr.Zero && Win32Native.GetWindowRect(h, out var rect) && rect.Contains(x, y);
    }

    /// <summary>锚定到指定控件正上方（若上方空间不足则自动贴靠屏幕内安全区）。</summary>
    public void PositionAboveAnchor(FrameworkElement anchor, Rect screenBounds, double gap = 10)
    {
        UpdateLayout();
        var dpi = VisualTreeHelper.GetDpi(anchor);
        var sx = dpi.DpiScaleX > 0 ? dpi.DpiScaleX : 1.0;
        var sy = dpi.DpiScaleY > 0 ? dpi.DpiScaleY : 1.0;

        var screenPt = anchor.PointToScreen(new Point(0, 0));
        var anchorLeft = screenPt.X / sx;
        var anchorTop = screenPt.Y / sy;
        var anchorCenterX = anchorLeft + anchor.ActualWidth / 2.0;

        var popupW = ActualWidth > 0 ? ActualWidth : Width;
        var popupH = ActualHeight > 0 ? ActualHeight : Math.Min(MaxHeight, 360);

        var left = Math.Clamp(anchorCenterX - popupW / 2.0, screenBounds.Left + 16, screenBounds.Right - popupW - 16);
        var top = anchorTop - popupH - gap;
        if (top < screenBounds.Top + 16)
            top = Math.Min(screenBounds.Bottom - popupH - 16, anchorTop + anchor.ActualHeight + gap);

        Left = left;
        Top = top;
        _glassHost.SyncGeometryAndZOrder();
    }

    public void PositionCenteredAboveDock(Window dock, Rect screenBounds, double gap = 12)
    {
        UpdateLayout();
        var popupW = ActualWidth > 0 ? ActualWidth : Width;
        var popupH = ActualHeight > 0 ? ActualHeight : Math.Min(MaxHeight, 400);
        Left = Math.Clamp(dock.Left + (dock.Width - popupW) / 2.0, screenBounds.Left + 16, screenBounds.Right - popupW - 16);
        Top = Math.Max(screenBounds.Top + 16, dock.Top - popupH - gap);
        _glassHost.SyncGeometryAndZOrder();
    }
}

/// <summary>与 macOS DockSyncPopovers / DockPreview 对齐的轻量化浮层工厂。</summary>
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

        var header = new DockPanel { Margin = new Thickness(0, 0, 0, 10) };
        var title = new TextBlock { Text = "局域网同步", FontSize = 14, FontWeight = FontWeights.SemiBold, VerticalAlignment = VerticalAlignment.Center };
        var openFull = SubtleLinkButton("管理全部");
        DockPanel.SetDock(openFull, Dock.Right);
        header.Children.Add(openFull);
        header.Children.Add(title);
        root.Children.Add(header);

        var summaryText = new TextBlock
        {
            Text = $"本机：{app.Identity.DeviceName} · 端口 {app.LocalPort} · 在线 {app.OnlinePeerCount} 台",
            FontSize = 11.5,
            Opacity = 0.72,
            Margin = new Thickness(0, 0, 0, 8),
            TextWrapping = TextWrapping.Wrap
        };
        root.Children.Add(summaryText);

        var peerStack = new StackPanel { Margin = new Thickness(0, 0, 0, 10) };
        var scroll = new ScrollViewer
        {
            MaxHeight = 220,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            Content = peerStack
        };
        root.Children.Add(scroll);

        var actions = new DockPanel();
        var reconnect = AccentPillButton("立即重连");
        var refresh = SubtlePillButton("刷新");
        refresh.Margin = new Thickness(6, 0, 0, 0);
        var btnRow = new StackPanel { Orientation = Orientation.Horizontal };
        btnRow.Children.Add(reconnect);
        btnRow.Children.Add(refresh);
        actions.Children.Add(btnRow);
        root.Children.Add(actions);

        var popup = new DockGlassPopupWindow(owner, root, width: 340, maxHeight: 400);

        async Task LoadPeersAsync()
        {
            peerStack.Children.Clear();
            summaryText.Text = $"本机：{app.Identity.DeviceName} · 端口 {app.LocalPort} · 在线 {app.OnlinePeerCount} 台";
            try
            {
                var peers = await app.UiStore.GetPeersAsync();
                var online = app.OnlinePeerIds;
                if (peers.Count == 0)
                {
                    peerStack.Children.Add(new TextBlock
                    {
                        Text = "尚未配对其他局域网设备，可在设置中扫码或近场配对。",
                        FontSize = 12,
                        Opacity = 0.65,
                        TextWrapping = TextWrapping.Wrap,
                        Margin = new Thickness(0, 6, 0, 6)
                    });
                    return;
                }
                foreach (var p in peers)
                {
                    var isOnline = !p.IsRevoked && online.Contains(p.DeviceId);
                    var card = new Border
                    {
                        CornerRadius = new CornerRadius(10),
                        Background = UiHelpers.FrozenBrush(dark ? Color.FromArgb(0x20, 0xFF, 0xFF, 0xFF) : Color.FromArgb(0x90, 0xFF, 0xFF, 0xFF)),
                        Padding = new Thickness(10, 7, 10, 7),
                        Margin = new Thickness(0, 0, 0, 6)
                    };
                    var row = new DockPanel();
                    var dot = new Ellipse
                    {
                        Width = 8,
                        Height = 8,
                        Fill = UiHelpers.FrozenBrush(p.IsRevoked
                            ? Color.FromRgb(0xEF, 0x44, 0x44)
                            : isOnline ? Color.FromRgb(0x22, 0xC5, 0x5E) : Color.FromRgb(0x9C, 0xA3, 0xAF)),
                        Margin = new Thickness(0, 0, 8, 0),
                        VerticalAlignment = VerticalAlignment.Center
                    };
                    var statusLbl = new TextBlock
                    {
                        Text = p.IsRevoked ? "已撤销" : isOnline ? "在线" : "离线",
                        FontSize = 11,
                        Opacity = 0.72,
                        VerticalAlignment = VerticalAlignment.Center
                    };
                    DockPanel.SetDock(statusLbl, Dock.Right);
                    DockPanel.SetDock(dot, Dock.Left);
                    row.Children.Add(statusLbl);
                    row.Children.Add(dot);

                    var info = new StackPanel();
                    info.Children.Add(new TextBlock { Text = p.DeviceName, FontSize = 12.5, FontWeight = FontWeights.Medium });
                    info.Children.Add(new TextBlock
                    {
                        Text = string.IsNullOrWhiteSpace(p.Host) ? p.Platform : $"{p.Host}:{p.Port}",
                        FontSize = 10.5,
                        Opacity = 0.6
                    });
                    row.Children.Add(info);
                    card.Child = row;
                    peerStack.Children.Add(card);
                }
            }
            catch { }
        }

        openFull.Click += (_, _) => { popup.Close(); app.ShowLanStatus(); };
        refresh.Click += async (_, _) => await LoadPeersAsync();
        reconnect.Click += async (_, _) => { app.ForceReconnect(); await Task.Delay(350); await LoadPeersAsync(); };
        popup.Loaded += async (_, _) => await LoadPeersAsync();
        return popup;
    }

    public static DockGlassPopupWindow CreateCloudPopover(App app, DockWindow owner)
    {
        var dark = WindowMaterialService.IsDarkMode();
        var root = new StackPanel();

        var header = new DockPanel { Margin = new Thickness(0, 0, 0, 10) };
        var title = new TextBlock { Text = "云端同步 (Go Hub)", FontSize = 14, FontWeight = FontWeights.SemiBold, VerticalAlignment = VerticalAlignment.Center };
        var openFull = SubtleLinkButton("云端记录与设备");
        DockPanel.SetDock(openFull, Dock.Right);
        header.Children.Add(openFull);
        header.Children.Add(title);
        root.Children.Add(header);

        var configured = app.CurrentSettings.HubEnabled && !string.IsNullOrWhiteSpace(app.CurrentSettings.HubUrl);
        var stateText = !configured
            ? "未配置自建云端 Hub（纯局域网模式运行中）"
            : app.HubConnectionState switch
            {
                HubConnectionState.Connected => $"已连接 · {app.CurrentSettings.HubUrl}",
                HubConnectionState.Connecting => $"正在连接 · {app.CurrentSettings.HubUrl}",
                _ => $"未连接 · {app.CurrentSettings.HubUrl}"
            };

        var statusCard = new Border
        {
            CornerRadius = new CornerRadius(10),
            Background = UiHelpers.FrozenBrush(dark ? Color.FromArgb(0x20, 0xFF, 0xFF, 0xFF) : Color.FromArgb(0x90, 0xFF, 0xFF, 0xFF)),
            Padding = new Thickness(11, 9, 11, 9),
            Margin = new Thickness(0, 0, 0, 10)
        };
        var statusStack = new StackPanel();
        statusStack.Children.Add(new TextBlock { Text = stateText, FontSize = 12, TextWrapping = TextWrapping.Wrap });
        if (!string.IsNullOrWhiteSpace(app.HubServerVersion))
            statusStack.Children.Add(new TextBlock { Text = $"服务端版本：{app.HubServerVersion}", FontSize = 11, Opacity = 0.65, Margin = new Thickness(0, 3, 0, 0) });
        statusCard.Child = statusStack;
        root.Children.Add(statusCard);

        var btnRow = new StackPanel { Orientation = Orientation.Horizontal };
        if (configured)
        {
            var reconnect = AccentPillButton("立即重连");
            reconnect.Click += (_, _) => app.ForceReconnect();
            btnRow.Children.Add(reconnect);

            var records = SubtlePillButton("查看云端记录");
            records.Margin = new Thickness(6, 0, 0, 0);
            records.Click += (_, _) => { app.ShowCloudStatus(); };
            btnRow.Children.Add(records);
        }
        else
        {
            var openSettings = AccentPillButton("前往配置 Hub");
            openSettings.Click += (_, _) => app.ShowSettings(4);
            btnRow.Children.Add(openSettings);
        }
        root.Children.Add(btnRow);

        var popup = new DockGlassPopupWindow(owner, root, width: 340, maxHeight: 360);
        openFull.Click += (_, _) => { popup.Close(); app.ShowCloudStatus(); };
        return popup;
    }

    public static DockGlassPopupWindow CreateTransfersPopover(App app, DockWindow owner)
    {
        var dark = WindowMaterialService.IsDarkMode();
        var root = new StackPanel();

        var header = new DockPanel { Margin = new Thickness(0, 0, 0, 10) };
        var title = new TextBlock { Text = "传输中心", FontSize = 14, FontWeight = FontWeights.SemiBold, VerticalAlignment = VerticalAlignment.Center };
        var openFull = SubtleLinkButton("展开完整列表");
        DockPanel.SetDock(openFull, Dock.Right);
        header.Children.Add(openFull);
        header.Children.Add(title);
        root.Children.Add(header);

        var listStack = new StackPanel();
        var scroll = new ScrollViewer
        {
            MaxHeight = 260,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            Content = listStack
        };
        root.Children.Add(scroll);

        var clearBtn = SubtlePillButton("清除已完成");
        clearBtn.HorizontalAlignment = HorizontalAlignment.Right;
        clearBtn.Margin = new Thickness(0, 8, 0, 0);
        root.Children.Add(clearBtn);

        var popup = new DockGlassPopupWindow(owner, root, width: 360, maxHeight: 420);

        void Render()
        {
            listStack.Children.Clear();
            var rows = app.SnapshotTransfers();
            if (rows.Count == 0)
            {
                listStack.Children.Add(new TextBlock
                {
                    Text = "暂无活跃或近期的文件传输任务。",
                    FontSize = 12,
                    Opacity = 0.65,
                    Margin = new Thickness(0, 8, 0, 8)
                });
                return;
            }
            foreach (var t in rows.Take(12))
            {
                var card = new Border
                {
                    CornerRadius = new CornerRadius(10),
                    Background = UiHelpers.FrozenBrush(dark ? Color.FromArgb(0x20, 0xFF, 0xFF, 0xFF) : Color.FromArgb(0x90, 0xFF, 0xFF, 0xFF)),
                    Padding = new Thickness(10, 7, 10, 7),
                    Margin = new Thickness(0, 0, 0, 6)
                };
                var stack = new StackPanel();
                var top = new DockPanel();
                var route = t.SourceKind == "lan" ? "局域网" : "云端";
                var dir = t.Direction == "download" ? "下载" : "上传";
                var pct = (int)Math.Round(t.Progress * 100);
                var status = new TextBlock
                {
                    Text = t.State == "running" ? $"{pct}%" : t.State == "completed" ? "已完成" : t.State == "failed" ? "失败" : t.State,
                    FontSize = 11,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = UiHelpers.FrozenBrush(t.State == "failed" ? Color.FromRgb(0xEF, 0x44, 0x44) : Color.FromRgb(0x16, 0x77, 0xFF))
                };
                DockPanel.SetDock(status, Dock.Right);
                top.Children.Add(status);
                top.Children.Add(new TextBlock
                {
                    Text = $"{route}{dir} · {(t.PlaintextBytes > 0 ? UiHelpers.FormatBytes(t.PlaintextBytes) : t.SyncKey[..Math.Min(8, t.SyncKey.Length)])}",
                    FontSize = 12,
                    TextTrimming = TextTrimming.CharacterEllipsis
                });
                stack.Children.Add(top);

                if (t.State is "running" or "pending")
                {
                    var barTrack = new Border
                    {
                        Height = 3.5,
                        CornerRadius = new CornerRadius(2),
                        Background = UiHelpers.FrozenBrush(Color.FromArgb(0x24, 0x0A, 0x84, 0xFF)),
                        Margin = new Thickness(0, 5, 0, 0),
                        ClipToBounds = true
                    };
                    barTrack.Child = new Border
                    {
                        CornerRadius = new CornerRadius(2),
                        Background = UiHelpers.FrozenBrush(Color.FromRgb(0x0A, 0x84, 0xFF)),
                        HorizontalAlignment = HorizontalAlignment.Left,
                        Width = Math.Max(6, 300 * Math.Clamp(t.Progress, 0.02, 1.0))
                    };
                    stack.Children.Add(barTrack);
                }

                card.Child = stack;
                listStack.Children.Add(card);
            }
        }

        var timer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(250) };
        timer.Tick += (_, _) => { timer.Stop(); if (popup.IsVisible) Render(); };
        void OnUpdated() { if (popup.IsVisible && !timer.IsEnabled) timer.Start(); }

        app.TransfersUpdated += OnUpdated;
        popup.Closed += (_, _) => { timer.Stop(); app.TransfersUpdated -= OnUpdated; };
        clearBtn.Click += (_, _) => { app.ClearCompletedTransfers(); Render(); };
        openFull.Click += (_, _) => { popup.Close(); app.ShowTransferCenter(); };
        Render();
        return popup;
    }

    public static DockGlassPopupWindow CreateNewGroupPopover(
        DockWindow owner,
        Func<string, string, Task> onCreate,
        Action onManageAll)
    {
        var dark = WindowMaterialService.IsDarkMode();
        var selectedColor = GroupPalette[0];
        var root = new StackPanel();

        var header = new DockPanel { Margin = new Thickness(0, 0, 0, 10) };
        var title = new TextBlock { Text = "新建分组", FontSize = 13.5, FontWeight = FontWeights.SemiBold, VerticalAlignment = VerticalAlignment.Center };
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

    /// <summary>锚定在卡片正上方的无框圆角玻璃悬浮预览窗（不抢焦点、不截断鼠标）。</summary>
    public static DockGlassPopupWindow CreateCardHoverPreview(App app, ClipboardDetailRow detail, DockWindow owner)
    {
        var dark = WindowMaterialService.IsDarkMode();
        var fg = UiHelpers.FrozenBrush(dark ? Color.FromRgb(0xF5, 0xF5, 0xF5) : Color.FromRgb(0x17, 0x17, 0x17));
        UIElement body;
        double targetWidth = 440;
        double targetMaxH = 380;

        if (detail.Kind == "image")
        {
            targetWidth = 480;
            targetMaxH = 420;
            var fullPath = app.ResolveDataPath(detail.Content);
            var container = new Grid { MinHeight = 140 };
            var loading = new TextBlock
            {
                Text = File.Exists(fullPath) ? "正在加载预览…" : "远端图片尚未下载",
                FontSize = 12,
                Opacity = 0.65,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center
            };
            container.Children.Add(loading);
            body = container;

            var imgPopup = new DockGlassPopupWindow(owner, body, width: targetWidth, maxHeight: targetMaxH, nonActivating: true);
            if (File.Exists(fullPath))
            {
                _ = BitmapMemoryCache.LoadAsync(fullPath, decodePixelWidth: 960).ContinueWith(t =>
                {
                    if (t.Status != TaskStatus.RanToCompletion || t.Result is null) return;
                    var bmp = t.Result;
                    imgPopup.Dispatcher.BeginInvoke(() =>
                    {
                        if (!imgPopup.IsVisible) return;
                        container.Children.Clear();
                        container.Children.Add(new Image
                        {
                            Source = bmp,
                            Stretch = Stretch.Uniform,
                            MaxHeight = 380,
                            SnapsToDevicePixels = true
                        });
                    });
                }, TaskScheduler.Default);
            }
            return imgPopup;
        }

        var contentText = detail.IsSensitive && app.CurrentSettings.RedactSecrets
            ? "••••••••••••••••\n敏感内容已脱敏（按空格打开详情可临时查看）"
            : detail.Kind == "files"
                ? string.Join(Environment.NewLine, JsonSerializer.Deserialize<string[]>(detail.Content) ?? [])
                : detail.Content;

        if (contentText.Length > 4000)
            contentText = contentText[..4000] + "\n…";

        var stack = new StackPanel();
        if (!string.IsNullOrWhiteSpace(detail.Note))
        {
            var noteRow = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 0, 0, 8) };
            noteRow.Children.Add(new LucideIcon { Glyph = "NotebookPen", Size = 13, IconBrush = UiHelpers.FrozenBrush(Color.FromRgb(0x16, 0x77, 0xFF)), Margin = new Thickness(0, 0, 5, 0) });
            noteRow.Children.Add(new TextBlock { Text = detail.Note, FontSize = 12, FontWeight = FontWeights.Medium, Foreground = UiHelpers.FrozenBrush(Color.FromRgb(0x16, 0x77, 0xFF)), TextTrimming = TextTrimming.CharacterEllipsis });
            stack.Children.Add(noteRow);
        }

        if (detail.SubKind == "color" && CssSwatchParser.TryParseBrush(detail.Content) is { } swatch)
        {
            stack.Children.Add(new Border
            {
                Height = 110,
                CornerRadius = new CornerRadius(12),
                Background = swatch,
                BorderBrush = UiHelpers.FrozenBrush(Color.FromArgb(0x22, 0x00, 0x00, 0x00)),
                BorderThickness = new Thickness(1),
                Margin = new Thickness(0, 0, 0, 10)
            });
        }

        var scroller = new ScrollViewer
        {
            MaxHeight = 320,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            Content = new TextBlock
            {
                Text = contentText,
                Foreground = fg,
                FontSize = 13,
                LineHeight = 20,
                TextWrapping = TextWrapping.Wrap
            }
        };
        stack.Children.Add(scroller);
        body = stack;

        return new DockGlassPopupWindow(owner, body, width: targetWidth, maxHeight: targetMaxH, nonActivating: true);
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
                Child = new TextBlock { Text = key, FontFamily = new FontFamily("Consolas"), FontSize = 11, FontWeight = FontWeights.SemiBold }
            };
            DockPanel.SetDock(badge, Dock.Right);
            row.Children.Add(badge);
            row.Children.Add(new TextBlock { Text = desc, FontSize = 12, VerticalAlignment = VerticalAlignment.Center, Opacity = 0.86 });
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
