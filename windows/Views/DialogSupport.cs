using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using PurePaste.Platform;
using PurePaste.Storage;
using PurePaste.Sync;
using QRCoder;
using Brush = System.Windows.Media.Brush;
using Color = System.Windows.Media.Color;

namespace PurePaste.Views;

public static class DialogSupport
{
    public static string? Prompt(Window owner, string title, string message, string? initial = null, bool multiline = false)
    {
        var input = new TextBox
        {
            Text = initial ?? string.Empty,
            Margin = new Thickness(0, 10, 0, 16),
            MinWidth = 380,
            AcceptsReturn = multiline,
            TextWrapping = multiline ? TextWrapping.Wrap : TextWrapping.NoWrap,
            MinHeight = multiline ? 110 : 32,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto
        };
        var accepted = false;
        var window = new Window
        {
            Owner = owner,
            Title = title,
            SizeToContent = SizeToContent.WidthAndHeight,
            WindowStartupLocation = WindowStartupLocation.CenterOwner,
            ResizeMode = ResizeMode.NoResize,
            ShowInTaskbar = false,
            Content = new StackPanel { Margin = new Thickness(22, 18, 22, 20) }
        };
        WindowMaterialService.AttachMica(window);

        var panel = (StackPanel)window.Content;
        panel.Children.Add(new TextBlock { Text = message, TextWrapping = TextWrapping.Wrap, MaxWidth = 440, FontSize = 13 });
        panel.Children.Add(input);
        var buttons = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right };
        var cancel = new Button { Content = "取消", MinWidth = 82, Margin = new Thickness(0, 0, 8, 0), IsCancel = true };
        var okay = new Button { Content = "确定", MinWidth = 82, IsDefault = true };
        okay.SetResourceReference(FrameworkElement.StyleProperty, "AccentButtonStyle");
        okay.Click += (_, _) => { accepted = true; window.Close(); };
        buttons.Children.Add(cancel);
        buttons.Children.Add(okay);
        panel.Children.Add(buttons);
        window.Loaded += (_, _) => { input.Focus(); input.SelectAll(); };
        window.ShowDialog();
        return accepted ? input.Text : null;
    }

    public static (string Name, string Icon, bool IsHidden)? PromptGroupEditor(
        Window owner, string title, ClipboardGroupRow? existing = null)
    {
        string[] presetIcons = ["📋", "⭐", "💼", "💻", "🎨", "🔗", "📷", "📁", "📝", "🔒", "🔖", "🚀", "📌", "💬", "🛠", "🎯"];
        var selectedIcon = string.IsNullOrWhiteSpace(existing?.Icon) ? "📋" : existing.Icon;
        var accepted = false;

        var window = new Window
        {
            Owner = owner,
            Title = title,
            Width = 440,
            SizeToContent = SizeToContent.Height,
            WindowStartupLocation = WindowStartupLocation.CenterOwner,
            ResizeMode = ResizeMode.NoResize,
            ShowInTaskbar = false
        };
        WindowMaterialService.AttachMica(window);

        var root = new StackPanel { Margin = new Thickness(22, 18, 22, 20) };
        root.Children.Add(new TextBlock { Text = "分组名称", FontSize = 12.5, Opacity = 0.8, Margin = new Thickness(0, 0, 0, 6) });
        var nameBox = new TextBox { Text = existing?.Name ?? string.Empty, Margin = new Thickness(0, 0, 0, 14) };
        root.Children.Add(nameBox);

        root.Children.Add(new TextBlock { Text = "选择图标", FontSize = 12.5, Opacity = 0.8, Margin = new Thickness(0, 0, 0, 6) });
        var iconPreviewBox = new TextBox { Text = selectedIcon, Width = 64, HorizontalContentAlignment = HorizontalAlignment.Center, FontSize = 16 };
        var iconGrid = new WrapPanel { Margin = new Thickness(0, 6, 0, 14) };
        var iconButtons = new List<(Button Btn, string Icon)>();

        void HighlightSelected(string current)
        {
            foreach (var (btn, ic) in iconButtons)
            {
                if (ic == current)
                {
                    btn.SetResourceReference(Control.BorderBrushProperty, "AccentFillColorDefaultBrush");
                    btn.BorderThickness = new Thickness(2);
                }
                else
                {
                    btn.SetResourceReference(Control.BorderBrushProperty, "ControlStrokeColorDefaultBrush");
                    btn.BorderThickness = new Thickness(1);
                }
            }
        }

        foreach (var icon in presetIcons)
        {
            var captured = icon;
            var btn = new Button
            {
                Content = captured,
                Width = 42,
                Height = 36,
                FontSize = 16,
                Padding = new Thickness(0),
                Margin = new Thickness(0, 0, 6, 6)
            };
            btn.Click += (_, _) =>
            {
                selectedIcon = captured;
                iconPreviewBox.Text = captured;
                HighlightSelected(captured);
            };
            iconButtons.Add((btn, captured));
            iconGrid.Children.Add(btn);
        }
        HighlightSelected(selectedIcon);
        iconPreviewBox.TextChanged += (_, _) =>
        {
            var t = iconPreviewBox.Text.Trim();
            if (!string.IsNullOrEmpty(t))
            {
                selectedIcon = t;
                HighlightSelected(t);
            }
        };

        var customRow = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 0, 0, 4) };
        customRow.Children.Add(iconPreviewBox);
        customRow.Children.Add(new TextBlock
        {
            Text = "可点选下方常用图标或直接输入自定义图标字符",
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(10, 0, 0, 0),
            FontSize = 11.5,
            Opacity = 0.7
        });
        root.Children.Add(customRow);
        root.Children.Add(iconGrid);

        var hiddenBox = new CheckBox
        {
            Content = "在剪贴板顶部标签栏中隐藏此分组",
            IsChecked = existing?.IsHidden == true,
            Margin = new Thickness(0, 0, 0, 16)
        };
        root.Children.Add(hiddenBox);

        var buttons = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right };
        var cancel = new Button { Content = "取消", MinWidth = 82, Margin = new Thickness(0, 0, 8, 0), IsCancel = true };
        var save = new Button { Content = "保存", MinWidth = 82, IsDefault = true };
        save.SetResourceReference(FrameworkElement.StyleProperty, "AccentButtonStyle");
        save.Click += (_, _) =>
        {
            if (string.IsNullOrWhiteSpace(nameBox.Text))
            {
                MessageBox.Show(window, "请输入分组名称。", "PurePaste", MessageBoxButton.OK, MessageBoxImage.Warning);
                nameBox.Focus();
                return;
            }
            accepted = true;
            window.Close();
        };
        buttons.Children.Add(cancel);
        buttons.Children.Add(save);
        root.Children.Add(buttons);

        window.Content = root;
        window.Loaded += (_, _) => { nameBox.Focus(); nameBox.SelectAll(); };
        window.ShowDialog();

        if (!accepted) return null;
        var finalIcon = string.IsNullOrWhiteSpace(iconPreviewBox.Text) ? "📋" : iconPreviewBox.Text.Trim();
        return (nameBox.Text.Trim(), finalIcon, hiddenBox.IsChecked == true);
    }

    public static string FormatSas(string sas)
    {
        var clean = new string(sas.Where(char.IsDigit).ToArray());
        return clean.Length == 6 ? $"{clean[..3]} {clean[3..]}" : sas;
    }

    /// <summary>现代 Fluent 配对对话框：本机二维码与配对链接 + 附近局域网设备 + 粘贴导入 + 智能空间冲突检测与 XXX XXX SAS 核验。</summary>
    public static bool ShowPairingDialog(App app, WindowsUiStore store, Window owner)
    {
        var pairedAny = false;
        var window = new Window
        {
            Owner = owner,
            Title = "添加设备 / 配对（SAS 六位码认证）",
            Width = 660,
            Height = 620,
            MinWidth = 600,
            MinHeight = 540,
            WindowStartupLocation = WindowStartupLocation.CenterOwner,
            ShowInTaskbar = false
        };
        WindowMaterialService.AttachMica(window);

        var root = new DockPanel { Margin = new Thickness(18, 14, 18, 16) };

        var statusBanner = new TextBlock
        {
            Text = "两端配对通过 ECDHE + SPKI 固定与六位 SAS 验证码完成，二维码不包含空间密钥或 Hub Token。",
            FontSize = 12,
            Opacity = 0.75,
            TextWrapping = TextWrapping.Wrap,
            Margin = new Thickness(0, 0, 0, 12)
        };
        DockPanel.SetDock(statusBanner, Dock.Top);
        root.Children.Add(statusBanner);

        var footer = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            HorizontalAlignment = HorizontalAlignment.Right,
            Margin = new Thickness(0, 12, 0, 0)
        };
        var closeBtn = new Button { Content = "关闭", MinWidth = 88, IsCancel = true };
        footer.Children.Add(closeBtn);
        DockPanel.SetDock(footer, Dock.Bottom);
        root.Children.Add(footer);

        var tabs = new TabControl();

        // Tab 1: 展示本机二维码 & 配对链接
        var qrGrid = new Grid { Margin = new Thickness(12) };
        qrGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        qrGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        qrGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

        var qrBorder = new Border
        {
            Width = 236,
            Height = 236,
            CornerRadius = new CornerRadius(12),
            Padding = new Thickness(12),
            Background = Brushes.White,
            BorderThickness = new Thickness(1),
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center
        };
        qrBorder.SetResourceReference(Border.BorderBrushProperty, "CardStrokeColorDefaultBrush");
        var qrImage = new Image { Stretch = Stretch.Uniform };
        var qrPlaceholder = new TextBlock
        {
            Text = "正在生成本机配对二维码…",
            Foreground = Brushes.Gray,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
            TextWrapping = TextWrapping.Wrap,
            TextAlignment = TextAlignment.Center
        };
        var qrHost = new Grid();
        qrHost.Children.Add(qrPlaceholder);
        qrHost.Children.Add(qrImage);
        qrBorder.Child = qrHost;
        Grid.SetRow(qrBorder, 0);
        qrGrid.Children.Add(qrBorder);

        var payloadBox = new TextBox
        {
            IsReadOnly = true,
            TextWrapping = TextWrapping.Wrap,
            Height = 68,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            FontFamily = new FontFamily("Consolas"),
            FontSize = 11.5,
            Margin = new Thickness(0, 14, 0, 10)
        };
        Grid.SetRow(payloadBox, 1);
        qrGrid.Children.Add(payloadBox);

        var qrActions = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Center };
        var copyLinkBtn = new Button { Content = "复制配对链接", MinWidth = 116 };
        copyLinkBtn.SetResourceReference(FrameworkElement.StyleProperty, "AccentButtonStyle");
        var refreshQrBtn = new Button { Content = "刷新二维码", Margin = new Thickness(8, 0, 0, 0) };
        var copyFeedback = new TextBlock
        {
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(10, 0, 0, 0),
            FontSize = 12,
            Foreground = new SolidColorBrush(Color.FromRgb(0x16, 0xA3, 0x4A))
        };
        qrActions.Children.Add(copyLinkBtn);
        qrActions.Children.Add(refreshQrBtn);
        qrActions.Children.Add(copyFeedback);
        Grid.SetRow(qrActions, 2);
        qrGrid.Children.Add(qrActions);

        tabs.Items.Add(new TabItem { Header = "本机配对码", Content = qrGrid });

        // Tab 2: 发现附近设备 & 粘贴配对链接
        var joinPanel = new DockPanel { Margin = new Thickness(12) };

        var importCard = new Border
        {
            CornerRadius = new CornerRadius(8),
            Padding = new Thickness(12),
            BorderThickness = new Thickness(1),
            Margin = new Thickness(0, 10, 0, 0)
        };
        importCard.SetResourceReference(Border.BackgroundProperty, "CardBackgroundFillColorDefaultBrush");
        importCard.SetResourceReference(Border.BorderBrushProperty, "CardStrokeColorDefaultBrush");
        var importStack = new StackPanel();
        importStack.Children.Add(new TextBlock { Text = "粘贴配对链接或载荷（purepaste://pair?data=...）", FontWeight = FontWeights.SemiBold, FontSize = 12.5, Margin = new Thickness(0, 0, 0, 6) });
        var importBox = new TextBox
        {
            Height = 58,
            AcceptsReturn = true,
            TextWrapping = TextWrapping.Wrap,
            FontFamily = new FontFamily("Consolas"),
            FontSize = 11.5
        };
        importStack.Children.Add(importBox);
        var importBtn = new Button { Content = "解析并发起 SAS 配对", HorizontalAlignment = HorizontalAlignment.Left, Margin = new Thickness(0, 8, 0, 0) };
        importBtn.SetResourceReference(FrameworkElement.StyleProperty, "AccentButtonStyle");
        importStack.Children.Add(importBtn);
        importCard.Child = importStack;
        DockPanel.SetDock(importCard, Dock.Bottom);
        joinPanel.Children.Add(importCard);

        var nearbyHeader = new DockPanel { Margin = new Thickness(0, 0, 0, 8) };
        nearbyHeader.Children.Add(new TextBlock { Text = "附近局域网设备（mDNS 自动发现）", FontWeight = FontWeights.SemiBold, FontSize = 13, VerticalAlignment = VerticalAlignment.Center });
        var nearbyActions = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right };
        var refreshNearbyBtn = new Button { Content = "刷新列表" };
        var pairNearbyBtn = new Button { Content = "配对选中设备", Margin = new Thickness(8, 0, 0, 0) };
        pairNearbyBtn.SetResourceReference(FrameworkElement.StyleProperty, "AccentButtonStyle");
        nearbyActions.Children.Add(refreshNearbyBtn);
        nearbyActions.Children.Add(pairNearbyBtn);
        DockPanel.SetDock(nearbyActions, Dock.Right);
        nearbyHeader.Children.Add(nearbyActions);
        DockPanel.SetDock(nearbyHeader, Dock.Top);
        joinPanel.Children.Add(nearbyHeader);

        var nearbyList = new ListBox
        {
            Background = Brushes.Transparent,
            BorderThickness = new Thickness(1),
            Padding = new Thickness(4)
        };
        nearbyList.SetResourceReference(Control.BorderBrushProperty, "CardStrokeColorDefaultBrush");
        nearbyList.ItemTemplate = BuildNearbyPeerTemplate();

        var nearbyEmpty = new TextBlock
        {
            Text = "暂未发现附近局域网设备。\n请确认两台设备处于同一局域网并已开启局域网直连，或直接使用下方粘贴链接配对。",
            Opacity = 0.65,
            TextWrapping = TextWrapping.Wrap,
            TextAlignment = TextAlignment.Center,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(18)
        };
        var nearbyHost = new Grid();
        nearbyHost.Children.Add(nearbyList);
        nearbyHost.Children.Add(nearbyEmpty);
        joinPanel.Children.Add(nearbyHost);

        tabs.Items.Add(new TabItem { Header = "加入其他设备", Content = joinPanel });
        root.Children.Add(tabs);
        window.Content = root;

        async Task RefreshQrAsync()
        {
            try
            {
                var payload = await app.CreatePairingPayloadAsync();
                payloadBox.Text = payload;
                using var generator = new QRCodeGenerator();
                using var data = generator.CreateQrCode(payload, QRCodeGenerator.ECCLevel.Q);
                var bytes = new PngByteQRCode(data).GetGraphic(8);
                var bmp = new BitmapImage();
                using var stream = new MemoryStream(bytes);
                bmp.BeginInit();
                bmp.CacheOption = BitmapCacheOption.OnLoad;
                bmp.StreamSource = stream;
                bmp.EndInit();
                bmp.Freeze();
                qrImage.Source = bmp;
                qrPlaceholder.Visibility = Visibility.Collapsed;
            }
            catch (Exception ex)
            {
                payloadBox.Text = "暂不可用：" + ex.Message;
                qrImage.Source = null;
                qrPlaceholder.Text = "无法生成二维码\n" + ex.Message;
                qrPlaceholder.Visibility = Visibility.Visible;
            }
        }

        void RefreshNearby()
        {
            var peers = app.GetNearbyPeers().Select(p => new NearbyPeerDisplay(p)).ToArray();
            nearbyList.ItemsSource = peers;
            nearbyEmpty.Visibility = peers.Length == 0 ? Visibility.Visible : Visibility.Collapsed;
        }

        async Task ExecutePairAsync(Func<Task<PairTarget>> targetFactory, string? knownTargetSpaceId)
        {
            try
            {
                var state = await app.GetSyncStateAsync();
                var activePeers = (await store.GetPeersAsync()).Count(p => !p.IsRevoked);
                var sameSpace = !string.IsNullOrWhiteSpace(knownTargetSpaceId)
                    && string.Equals(knownTargetSpaceId, state.SpaceId, StringComparison.OrdinalIgnoreCase);

                // 仅当本机已有活跃配对设备且可能切换到不同空间时才弹出空间冲突确认
                if (activePeers > 0 && !sameSpace)
                {
                    var allowSwitch = MessageBox.Show(
                        window,
                        $"本机当前已加入空间“{state.SpaceName}”（已有 {activePeers} 台已配对设备）。\n\n继续配对将切换至目标设备的同步空间（不会删除本机剪贴板历史）。确定继续吗？",
                        "空间冲突确认",
                        MessageBoxButton.YesNo,
                        MessageBoxImage.Warning) == MessageBoxResult.Yes;
                    if (!allowSwitch) return;
                }

                var target = await targetFactory();
                var outcome = await app.PairAsync(
                    target,
                    (sas, _) => window.Dispatcher.InvokeAsync(() =>
                    {
                        var formatted = FormatSas(sas);
                        return MessageBox.Show(
                            window,
                            $"请在两台设备上核对以下 6 位安全验证码：\n\n        {formatted}\n\n两端显示完全一致吗？",
                            "SAS 六位码确认",
                            MessageBoxButton.YesNo,
                            MessageBoxImage.Question) == MessageBoxResult.Yes;
                    }).Task,
                    replaceExistingSpace: true);

                pairedAny = true;
                MessageBox.Show(window, $"已加入空间“{outcome.SpaceName}”，并完成与设备“{outcome.PeerName}”的配对。", "配对完成", MessageBoxButton.OK, MessageBoxImage.Information);
                await RefreshQrAsync();
                RefreshNearby();
            }
            catch (Exception ex)
            {
                MessageBox.Show(window, ex.Message, "配对失败", MessageBoxButton.OK, MessageBoxImage.Error);
            }
        }

        copyLinkBtn.Click += async (_, _) =>
        {
            try
            {
                await RefreshQrAsync();
                if (!payloadBox.Text.StartsWith("purepaste://", StringComparison.OrdinalIgnoreCase)) return;
                await app.CopyTextWithOriginAsync(payloadBox.Text, "pairing-payload");
                copyFeedback.Text = "✓ 已复制到剪贴板";
            }
            catch (Exception ex)
            {
                MessageBox.Show(window, ex.Message, "PurePaste", MessageBoxButton.OK, MessageBoxImage.Error);
            }
        };
        refreshQrBtn.Click += async (_, _) => { copyFeedback.Text = string.Empty; await RefreshQrAsync(); };
        refreshNearbyBtn.Click += (_, _) => RefreshNearby();
        pairNearbyBtn.Click += async (_, _) =>
        {
            if (nearbyList.SelectedItem is not NearbyPeerDisplay item)
            {
                MessageBox.Show(window, "请先选择一台附近设备。", "PurePaste", MessageBoxButton.OK, MessageBoxImage.Information);
                return;
            }
            pairNearbyBtn.IsEnabled = false;
            try
            {
                await ExecutePairAsync(() => app.ResolvePairTargetAsync(item.Peer), item.Peer.SpaceId);
            }
            finally { pairNearbyBtn.IsEnabled = true; }
        };
        importBtn.Click += async (_, _) =>
        {
            importBtn.IsEnabled = false;
            try
            {
                var raw = importBox.Text;
                string? targetSpace = TryExtractSpaceIdFromPayload(raw);
                await ExecutePairAsync(() => Task.FromResult(app.ParsePairTarget(raw)), targetSpace);
            }
            finally { importBtn.IsEnabled = true; }
        };

        window.Loaded += async (_, _) =>
        {
            RefreshNearby();
            await RefreshQrAsync();
        };
        window.ShowDialog();
        return pairedAny;
    }

    private static string? TryExtractSpaceIdFromPayload(string value)
    {
        try
        {
            var text = value.Trim();
            if (Uri.TryCreate(text, UriKind.Absolute, out var link)
                && link.Scheme.Equals("purepaste", StringComparison.OrdinalIgnoreCase))
            {
                var query = System.Web.HttpUtility.ParseQueryString(link.Query);
                var encoded = query["data"];
                if (string.IsNullOrWhiteSpace(encoded)) return null;
                text = System.Text.Encoding.UTF8.GetString(Crypto.SyncCrypto.FromBase64Url(encoded));
            }
            else if (!text.StartsWith('{'))
            {
                text = System.Text.Encoding.UTF8.GetString(Crypto.SyncCrypto.FromBase64Url(text));
            }
            using var doc = System.Text.Json.JsonDocument.Parse(text);
            return doc.RootElement.TryGetProperty("space_id", out var el) ? el.GetString() : null;
        }
        catch
        {
            return null;
        }
    }

    private static DataTemplate BuildNearbyPeerTemplate()
    {
        var borderFactory = new FrameworkElementFactory(typeof(Border));
        borderFactory.SetValue(Border.PaddingProperty, new Thickness(10, 8, 10, 8));
        borderFactory.SetValue(Border.MarginProperty, new Thickness(2, 2, 2, 4));
        borderFactory.SetValue(Border.CornerRadiusProperty, new CornerRadius(6));
        borderFactory.SetResourceReference(Border.BackgroundProperty, "CardBackgroundFillColorDefaultBrush");

        var dock = new FrameworkElementFactory(typeof(DockPanel));

        var icon = new FrameworkElementFactory(typeof(LucideIcon));
        icon.SetBinding(LucideIcon.GlyphProperty, new System.Windows.Data.Binding(nameof(NearbyPeerDisplay.PlatformGlyph)));
        icon.SetValue(LucideIcon.SizeProperty, 18.0);
        icon.SetValue(FrameworkElement.MarginProperty, new Thickness(0, 0, 10, 0));
        icon.SetValue(DockPanel.DockProperty, Dock.Left);
        dock.AppendChild(icon);

        var rightTag = new FrameworkElementFactory(typeof(TextBlock));
        rightTag.SetBinding(TextBlock.TextProperty, new System.Windows.Data.Binding(nameof(NearbyPeerDisplay.SpaceTag)));
        rightTag.SetValue(TextBlock.FontFamilyProperty, new FontFamily("Consolas"));
        rightTag.SetValue(TextBlock.FontSizeProperty, 11.5);
        rightTag.SetValue(UIElement.OpacityProperty, 0.7);
        rightTag.SetValue(FrameworkElement.VerticalAlignmentProperty, VerticalAlignment.Center);
        rightTag.SetValue(DockPanel.DockProperty, Dock.Right);
        dock.AppendChild(rightTag);

        var info = new FrameworkElementFactory(typeof(StackPanel));
        var nameText = new FrameworkElementFactory(typeof(TextBlock));
        nameText.SetBinding(TextBlock.TextProperty, new System.Windows.Data.Binding(nameof(NearbyPeerDisplay.Name)));
        nameText.SetValue(TextBlock.FontWeightProperty, FontWeights.SemiBold);
        nameText.SetValue(TextBlock.FontSizeProperty, 13.0);
        info.AppendChild(nameText);

        var detailText = new FrameworkElementFactory(typeof(TextBlock));
        detailText.SetBinding(TextBlock.TextProperty, new System.Windows.Data.Binding(nameof(NearbyPeerDisplay.Endpoint)));
        detailText.SetValue(TextBlock.FontSizeProperty, 11.5);
        detailText.SetValue(UIElement.OpacityProperty, 0.7);
        info.AppendChild(detailText);

        dock.AppendChild(info);
        borderFactory.AppendChild(dock);
        return new DataTemplate { VisualTree = borderFactory };
    }

    private sealed record NearbyPeerDisplay(DiscoveredPeer Peer)
    {
        public string Name => Peer.Name;
        public string Endpoint => $"{Peer.Platform} · {Peer.Host}:{Peer.Port}";
        public string SpaceTag => $"空间 {Peer.SpaceId[..Math.Min(8, Peer.SpaceId.Length)]}";
        public string PlatformGlyph => Peer.Platform.ToLowerInvariant() switch
        {
            "android" => "Smartphone",
            "macos" => "Laptop",
            _ => "Monitor"
        };
    }
}
