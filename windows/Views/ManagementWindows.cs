using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Media;
using Brush = System.Windows.Media.Brush;
using Color = System.Windows.Media.Color;
using PurePaste.Crypto;
using PurePaste.Storage;
using PurePaste.Sync;

namespace PurePaste.Views;

public static class ManagementWindows
{
    public static void ShowShortcutHelp(Window owner) => MessageBox.Show(
        owner,
        "Ctrl+F 搜索　Ctrl+K 快捷键\nCtrl+1…0 粘贴前十项　Enter 粘贴　Ctrl+Enter 纯文本粘贴\nCtrl+C 复制　Ctrl+O 打开链接　Ctrl+M 备注\nCtrl+D 收藏　Ctrl+T 置顶　Delete 删除\nCtrl+Q 收藏范围　Ctrl+N 分组　Ctrl+P 窗口置顶　Ctrl+, 设置\n←→ 切换卡片　↑↓ 切换分类　Space 预览　Esc 退出",
        "PurePaste 快捷键", MessageBoxButton.OK, MessageBoxImage.Information);

    public static void ShowTransferCenter(App app, Window? owner)
    {
        var window = ListWindow(owner, "传输中心", 920, 520);
        var root = (DockPanel)window.Content;
        var actions = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(12) };
        var refresh = new Button { Content = "刷新" };
        var retry = new Button { Content = "重试选中项", Margin = new Thickness(8, 0, 0, 0) };
        var cancel = new Button { Content = "取消选中项", Margin = new Thickness(8, 0, 0, 0) };
        var clearDone = new Button { Content = "清除已完成", Margin = new Thickness(8, 0, 0, 0) };
        actions.Children.Add(refresh);
        actions.Children.Add(retry);
        actions.Children.Add(cancel);
        actions.Children.Add(clearDone);
        DockPanel.SetDock(actions, Dock.Top);
        root.Children.Add(actions);

        var list = new ListView { Margin = new Thickness(12, 0, 12, 12) };
        root.Children.Add(list);

        void Load() =>
            list.ItemsSource = app.SnapshotTransfers().Select(row => new TransferDisplay(row)).ToArray();

        refresh.Click += (_, _) => Load();
        retry.Click += async (_, _) =>
        {
            if (list.SelectedItem is not TransferDisplay item) return;
            try
            {
                if (item.Row.Direction == "download")
                    await app.RequestRemoteFileAsync(item.Row.SyncKey);
                else
                    await app.RequestManualSyncAsync(item.Row.SyncKey, item.Row.SourceKind == "hub" ? "hub" : "lan");
                Load();
            }
            catch (Exception ex) { Error(window, ex); }
        };
        cancel.Click += async (_, _) =>
        {
            if (list.SelectedItem is not TransferDisplay item) return;
            try
            {
                await app.CancelTransferAsync(item.Row.SyncKey);
                Load();
            }
            catch (Exception ex) { Error(window, ex); }
        };
        clearDone.Click += (_, _) =>
        {
            app.ClearCompletedTransfers();
            Load();
        };

        Load();
        window.Show();
    }

    public static async void ShowLanStatus(App app, Window? owner)
    {
        var window = ListWindow(owner, "局域网与已配对设备", 880, 500);
        var root = (DockPanel)window.Content;
        var header = new TextBlock
        {
            Margin = new Thickness(12),
            Text = "已配对设备固定校验 P-256 证书 SPKI（纯 HTTP/1.1 Keep-Alive mTLS）；撤销后同步全空间，可随时恢复信任或重新配对。",
            TextWrapping = TextWrapping.Wrap
        };
        DockPanel.SetDock(header, Dock.Top);
        root.Children.Add(header);

        var buttons = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(12, 0, 12, 10) };
        var refresh = new Button { Content = "刷新" };
        var reconnect = new Button { Content = "立即重连", Margin = new Thickness(8, 0, 0, 0) };
        var remove = new Button { Content = "撤销选中设备", Margin = new Thickness(8, 0, 0, 0) };
        var restore = new Button { Content = "恢复信任", Margin = new Thickness(8, 0, 0, 0) };
        foreach (var btn in new[] { refresh, reconnect, remove, restore }) buttons.Children.Add(btn);
        DockPanel.SetDock(buttons, Dock.Top);
        root.Children.Add(buttons);

        var list = new ListView { Margin = new Thickness(12, 0, 12, 12) };
        root.Children.Add(list);

        async Task Load()
        {
            var online = app.OnlinePeerIds;
            list.ItemsSource = (await app.UiStore.GetPeersAsync())
                .Select(row => new PeerDisplay(row, online.Contains(row.DeviceId))).ToArray();
        }

        refresh.Click += async (_, _) => await Load();
        reconnect.Click += (_, _) =>
        {
            app.ForceReconnect();
            header.Text = $"已触发局域网重新发现与同步（当前在线 {app.OnlinePeerCount} 台）。";
        };
        remove.Click += async (_, _) =>
        {
            if (list.SelectedItem is not PeerDisplay item || item.Row.IsRevoked) return;
            if (MessageBox.Show(window, $"确定撤销设备“{item.Row.DeviceName}”的局域网信任吗？", "撤销设备", MessageBoxButton.YesNo, MessageBoxImage.Warning) != MessageBoxResult.Yes)
                return;
            await app.RevokePeerAsync(item.Row.DeviceId);
            await Load();
        };
        restore.Click += async (_, _) =>
        {
            if (list.SelectedItem is not PeerDisplay item || !item.Row.IsRevoked) return;
            await app.RestorePeerAsync(item.Row.DeviceId);
            await Load();
        };

        await Load();
        window.Show();
    }

    /// <summary>只读端到端解密云端剪贴板记录 + 云端设备 + 顶部配额卡（无单条删除/清空按钮）。</summary>
    public static async void ShowCloudStatus(App app, Window? owner)
    {
        var window = ListWindow(owner, "云端剪贴板记录与设备", 960, 680);
        var root = (DockPanel)window.Content;

        // 顶部配额卡
        var quotaCard = new Border
        {
            Margin = new Thickness(12, 12, 12, 8),
            Padding = new Thickness(14, 10, 14, 10),
            CornerRadius = new CornerRadius(10),
            BorderThickness = new Thickness(1),
            BorderBrush = new SolidColorBrush(Color.FromArgb(0x38, 0x80, 0x80, 0x80)),
            Background = new SolidColorBrush(Color.FromArgb(0x12, 0x00, 0x7A, 0xFF))
        };
        var quotaStack = new StackPanel();
        var quotaTitle = new TextBlock { Text = "云端空间配额", FontWeight = FontWeights.SemiBold, FontSize = 13.5 };
        var quotaBar = new System.Windows.Controls.ProgressBar { Height = 8, Minimum = 0, Maximum = 100, Value = 0, Margin = new Thickness(0, 6, 0, 6) };
        var quotaSummary = new TextBlock { Text = "正在连接 Go Hub v3…", FontSize = 12, Opacity = 0.85, TextWrapping = TextWrapping.Wrap };
        quotaStack.Children.Add(quotaTitle);
        quotaStack.Children.Add(quotaBar);
        quotaStack.Children.Add(quotaSummary);
        quotaCard.Child = quotaStack;
        DockPanel.SetDock(quotaCard, Dock.Top);
        root.Children.Add(quotaCard);

        // 操作栏（仅刷新、登记本机、撤销设备；绝不提供记录删除/清空按钮）
        var buttons = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(12, 0, 12, 8) };
        var refresh = new Button { Content = "刷新" };
        var register = new Button { Content = "登记本机", Margin = new Thickness(8, 0, 0, 0) };
        var revoke = new Button { Content = "撤销选中设备", Margin = new Thickness(8, 0, 0, 0) };
        var readonlyHint = new TextBlock
        {
            Text = "云端记录为只读端到端解密视图；如需清空云端空间请前往「设置 → 跨端同步」。",
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(14, 0, 0, 0),
            FontSize = 11.5,
            Opacity = 0.68
        };
        buttons.Children.Add(refresh);
        buttons.Children.Add(register);
        buttons.Children.Add(revoke);
        buttons.Children.Add(readonlyHint);
        DockPanel.SetDock(buttons, Dock.Top);
        root.Children.Add(buttons);

        var tabs = new System.Windows.Controls.TabControl { Margin = new Thickness(12, 0, 12, 12) };
        root.Children.Add(tabs);

        // Tab 1: 只读端到端解密云端剪贴板记录
        var recordsContainer = new DockPanel();
        var loadMoreBtn = new Button
        {
            Content = "加载更多云端记录",
            Margin = new Thickness(0, 8, 0, 0),
            HorizontalAlignment = HorizontalAlignment.Center,
            Visibility = Visibility.Collapsed
        };
        DockPanel.SetDock(loadMoreBtn, Dock.Bottom);
        recordsContainer.Children.Add(loadMoreBtn);

        var recordsPanel = new StackPanel { Margin = new Thickness(4) };
        var recordsScroll = new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            Content = recordsPanel
        };
        recordsContainer.Children.Add(recordsScroll);
        tabs.Items.Add(new TabItem { Header = "云端剪贴板记录", Content = recordsContainer });

        // Tab 2: 云端设备
        var deviceList = new ListView { Margin = new Thickness(4) };
        tabs.Items.Add(new TabItem { Header = "云端设备", Content = deviceList });

        long? nextBefore = null;
        var loadedRecords = new List<DecryptedCloudRecord>();

        void UpdateQuota(HubSpaceStatus? status)
        {
            if (status is null) return;
            var pct = status.MaxBytes > 0 ? Math.Min(100d, status.UsedBytes * 100d / status.MaxBytes) : 0d;
            quotaBar.Value = pct;
            var limitBytesText = status.MaxBytes > 0 ? FormatBytes(status.MaxBytes) : "不限";
            var limitItemsText = status.MaxItems > 0 ? $"{status.MaxItems} 条" : "不限";
            var retText = status.RetentionDays > 0 ? $"{status.RetentionDays} 天" : "永久";
            quotaSummary.Text =
                $"已用 {FormatBytes(status.UsedBytes)} / {limitBytesText}（{pct:F1}%） · 记录 {status.ItemCount} / {limitItemsText} · Blob {status.BlobCount} 个 · 保留 {retText} · 纪元 #{status.KeyEpoch} · Reset #{status.SpaceResetGeneration}";
        }

        UIElement BuildRecordCard(DecryptedCloudRecord rec)
        {
            var card = new Border
            {
                Margin = new Thickness(0, 0, 0, 8),
                Padding = new Thickness(12, 10, 12, 10),
                CornerRadius = new CornerRadius(9),
                BorderThickness = new Thickness(1),
                BorderBrush = new SolidColorBrush(Color.FromArgb(0x30, 0x80, 0x80, 0x80)),
                Background = new SolidColorBrush(Color.FromArgb(0x0A, 0x80, 0x80, 0x80))
            };
            var stack = new StackPanel();

            var top = new DockPanel { Margin = new Thickness(0, 0, 0, 4) };
            var kindText = rec.Kind switch { "image" => "图片", "files" => "文件", _ => rec.SubKind is "html" or "rtf" ? "富文本" : "文本" };
            var badges = $"{kindText}{(rec.IsPinned ? " 📌" : "")}{(rec.IsFavorite ? " ★" : "")}{(rec.IsSensitive ? " 🔒敏感" : "")}";
            top.Children.Add(new TextBlock { Text = badges, FontWeight = FontWeights.SemiBold, FontSize = 12.5 });
            var meta = new TextBlock
            {
                Text = $"#{rec.Seq} · {rec.ContentDeviceName} ({rec.Platform}) · {FriendlyTime(rec.CreatedAt)} · {FormatBytes(rec.SizeBytes)}",
                HorizontalAlignment = HorizontalAlignment.Right,
                FontSize = 11.5,
                Opacity = 0.72
            };
            DockPanel.SetDock(meta, Dock.Right);
            top.Children.Add(meta);
            stack.Children.Add(top);

            if (!string.IsNullOrWhiteSpace(rec.Note))
            {
                stack.Children.Add(new TextBlock
                {
                    Text = "✎ " + rec.Note,
                    Foreground = new SolidColorBrush(Color.FromRgb(0x00, 0x7A, 0xFF)),
                    FontSize = 11.5,
                    Margin = new Thickness(0, 0, 0, 4)
                });
            }

            var textContent = rec.IsSensitive && app.CurrentSettings.RedactSecrets
                ? "••••••  敏感内容已脱敏"
                : string.IsNullOrWhiteSpace(rec.Summary)
                    ? (rec.FileName ?? rec.Content)
                    : rec.Summary;
            stack.Children.Add(new TextBlock
            {
                Text = textContent.Length > 360 ? textContent[..360] + "…" : textContent,
                TextWrapping = TextWrapping.Wrap,
                FontSize = 12.5,
                Margin = new Thickness(0, 0, 0, 4)
            });

            if (rec.Kind == "image" && rec.ImageBlobAvailable)
            {
                var imgHolder = new StackPanel { Orientation = Orientation.Vertical, Margin = new Thickness(0, 4, 0, 0) };
                var loadBtn = new Button { Content = "加载加密图片预览", HorizontalAlignment = HorizontalAlignment.Left, Padding = new Thickness(10, 3, 10, 3) };
                loadBtn.Click += async (_, _) =>
                {
                    loadBtn.IsEnabled = false;
                    loadBtn.Content = "正在端到端解密…";
                    try
                    {
                        var path = await app.LoadCloudRecordImageAsync(rec);
                        var bmp = await BitmapMemoryCache.LoadAsync(path);
                        if (bmp is not null)
                        {
                            imgHolder.Children.Clear();
                            imgHolder.Children.Add(new Image
                            {
                                Source = bmp,
                                MaxHeight = 200,
                                MaxWidth = 360,
                                Stretch = Stretch.Uniform,
                                HorizontalAlignment = HorizontalAlignment.Left
                            });
                        }
                        else
                        {
                            loadBtn.Content = "图片预览解码失败";
                        }
                    }
                    catch (Exception ex)
                    {
                        loadBtn.Content = "解密失败：" + ex.Message;
                        loadBtn.IsEnabled = true;
                    }
                };
                imgHolder.Children.Add(loadBtn);
                stack.Children.Add(imgHolder);
            }

            card.Child = stack;
            return card;
        }

        void RenderRecords()
        {
            recordsPanel.Children.Clear();
            if (loadedRecords.Count == 0)
            {
                recordsPanel.Children.Add(new TextBlock
                {
                    Text = "云端暂无可展示的剪贴板记录。",
                    Margin = new Thickness(12, 24, 12, 12),
                    HorizontalAlignment = HorizontalAlignment.Center,
                    Opacity = 0.65
                });
            }
            else
            {
                foreach (var rec in loadedRecords) recordsPanel.Children.Add(BuildRecordCard(rec));
            }
            loadMoreBtn.Visibility = nextBefore is > 0 ? Visibility.Visible : Visibility.Collapsed;
        }

        async Task LoadInitialAsync()
        {
            try
            {
                quotaSummary.Text = "正在加载云端状态与端到端解密记录…";
                var devicesResp = await app.ListHubDevicesAsync();
                UpdateQuota(devicesResp.HubStatus);
                deviceList.ItemsSource = (devicesResp.Devices ?? [])
                    .Select(d => new HubDeviceDisplay(d)).ToArray();

                var page = await app.FetchDecryptedCloudRecordsAsync(null, 30);
                UpdateQuota(page.HubStatus);
                loadedRecords.Clear();
                loadedRecords.AddRange(page.Records);
                nextBefore = page.HasMore ? page.NextBeforeSeq : null;
                RenderRecords();
            }
            catch (Exception ex)
            {
                quotaSummary.Text = "读取失败：" + ex.Message;
                recordsPanel.Children.Clear();
                recordsPanel.Children.Add(new TextBlock { Text = "加载云端记录失败：" + ex.Message, Margin = new Thickness(12), TextWrapping = TextWrapping.Wrap });
            }
        }

        refresh.Click += async (_, _) => await LoadInitialAsync();
        loadMoreBtn.Click += async (_, _) =>
        {
            if (nextBefore is not > 0) return;
            loadMoreBtn.IsEnabled = false;
            try
            {
                var page = await app.FetchDecryptedCloudRecordsAsync(nextBefore, 30);
                UpdateQuota(page.HubStatus);
                loadedRecords.AddRange(page.Records);
                nextBefore = page.HasMore ? page.NextBeforeSeq : null;
                RenderRecords();
            }
            catch (Exception ex) { Error(window, ex); }
            finally { loadMoreBtn.IsEnabled = true; }
        };
        register.Click += async (_, _) =>
        {
            try
            {
                await app.RegisterHubDeviceAsync(typeof(App).Assembly.GetName().Version?.ToString(3) ?? "3.0.0");
                await LoadInitialAsync();
            }
            catch (Exception ex) { Error(window, ex); }
        };
        revoke.Click += async (_, _) =>
        {
            var id = (deviceList.SelectedItem as HubDeviceDisplay)?.Device.DeviceId
                ?? DialogSupport.Prompt(window, "撤销云端设备", "设备 ID：");
            if (string.IsNullOrWhiteSpace(id)) return;
            if (MessageBox.Show(window, $"确定撤销云端设备 {id} 吗？", "撤销云端设备", MessageBoxButton.YesNo, MessageBoxImage.Warning) != MessageBoxResult.Yes)
                return;
            try
            {
                await app.RevokeHubDeviceAsync(id.Trim());
                await LoadInitialAsync();
            }
            catch (Exception ex) { Error(window, ex); }
        };

        await LoadInitialAsync();
        window.Show();
    }

    public static async void ShowGroupManager(App app, Window? owner)
    {
        var window = ListWindow(owner, "分组管理", 620, 440);
        var root = (DockPanel)window.Content;
        var buttons = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(12) };
        var add = new Button { Content = "新建分组" };
        var rename = new Button { Content = "重命名", Margin = new Thickness(8, 0, 0, 0) };
        var hide = new Button { Content = "显示/隐藏", Margin = new Thickness(8, 0, 0, 0) };
        var remove = new Button { Content = "删除", Margin = new Thickness(8, 0, 0, 0) };
        foreach (var button in new[] { add, rename, hide, remove }) buttons.Children.Add(button);
        DockPanel.SetDock(buttons, Dock.Top);
        root.Children.Add(buttons);

        var list = new ListView { Margin = new Thickness(12, 0, 12, 12) };
        root.Children.Add(list);
        IReadOnlyList<ClipboardGroupRow> groups = [];

        async Task Load()
        {
            groups = await app.UiStore.GetGroupsAsync();
            list.ItemsSource = groups.Select(row => new GroupDisplay(row)).ToArray();
            app.RefreshDock();
        }

        async Task Save(ClipboardGroupRow? current, string name, bool hidden)
        {
            var now = Rfc3339Milliseconds.Now();
            var id = current?.Id ?? Uuid7.NewString();
            var createdAt = current?.CreatedAt ?? now;
            await app.Mutations.UpsertGroupAsync(
                new GroupUpsertInput(id, name, current?.Icon ?? "📋", hidden, current?.SortOrder ?? groups.Count, createdAt, now));
            app.SignalSync();
            await Load();
        }

        add.Click += async (_, _) =>
        {
            var name = DialogSupport.Prompt(window, "新建分组", "分组名称：");
            if (!string.IsNullOrWhiteSpace(name)) await Save(null, name.Trim(), false);
        };
        rename.Click += async (_, _) =>
        {
            if (list.SelectedItem is not GroupDisplay item) return;
            var name = DialogSupport.Prompt(window, "重命名分组", "分组名称：", item.Row.Name);
            if (!string.IsNullOrWhiteSpace(name)) await Save(item.Row, name.Trim(), item.Row.IsHidden);
        };
        hide.Click += async (_, _) =>
        {
            if (list.SelectedItem is GroupDisplay item)
                await Save(item.Row, item.Row.Name, !item.Row.IsHidden);
        };
        remove.Click += async (_, _) =>
        {
            if (list.SelectedItem is not GroupDisplay item
                || MessageBox.Show(window, $"确定删除分组“{item.Row.Name}”吗？条目不会被删除。", "删除分组", MessageBoxButton.YesNo, MessageBoxImage.Warning) != MessageBoxResult.Yes)
            {
                return;
            }
            await app.Mutations.DeleteGroupAsync(item.Row.Id);
            await Load();
        };

        await Load();
        window.Show();
    }

    public static async Task ShowPreviewAsync(App app, string id, Window owner)
    {
        var detail = await app.UiStore.GetDetailAsync(id);
        if (detail is null) return;
        var window = BuildPreviewWindow(app, detail, owner, modal: true);
        window.ShowDialog();
    }

    public static Window CreateNonModalPreview(App app, ClipboardDetailRow detail, Window owner) =>
        BuildPreviewWindow(app, detail, owner, modal: false);

    private static Window BuildPreviewWindow(App app, ClipboardDetailRow detail, Window owner, bool modal)
    {
        var window = new Window
        {
            Owner = owner,
            Title = "内容预览",
            Width = modal ? 760 : 540,
            Height = modal ? 560 : 380,
            MinWidth = 420,
            MinHeight = 280,
            WindowStartupLocation = WindowStartupLocation.CenterOwner,
            ShowInTaskbar = false,
            ShowActivated = modal
        };

        var root = new DockPanel();
        window.Content = root;

        if (detail.Kind == "image")
        {
            var fullPath = app.ResolveDataPath(detail.Content);
            var placeholder = new TextBlock
            {
                Text = File.Exists(fullPath) ? "正在加载图片…" : "图片尚未下载到本地。",
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center
            };
            root.Children.Add(placeholder);
            if (File.Exists(fullPath))
            {
                _ = BitmapMemoryCache.LoadAsync(fullPath).ContinueWith(t =>
                {
                    if (t.Status != TaskStatus.RanToCompletion || t.Result is null) return;
                    var bmp = t.Result;
                    window.Dispatcher.BeginInvoke(() =>
                    {
                        root.Children.Clear();
                        root.Children.Add(new Image
                        {
                            Source = bmp,
                            Stretch = Stretch.Uniform,
                            Margin = new Thickness(14)
                        });
                    });
                }, TaskScheduler.Default);
            }
            return window;
        }

        var toggle = new CheckBox
        {
            Content = "显示纯文本",
            Margin = new Thickness(14, 10, 14, 8),
            IsChecked = app.CurrentSettings.ShowOriginalPreview
        };
        DockPanel.SetDock(toggle, Dock.Top);
        root.Children.Add(toggle);

        var viewer = new RichTextBox
        {
            Margin = new Thickness(14, 0, 14, 14),
            IsReadOnly = true,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            BorderThickness = new Thickness(1)
        };
        root.Children.Add(viewer);

        void Render()
        {
            viewer.Document.Blocks.Clear();
            if (detail.IsSensitive && app.CurrentSettings.RedactSecrets && toggle.IsChecked != true)
            {
                viewer.Document.Blocks.Add(new Paragraph(new Run("••••••\n敏感内容已脱敏；勾选“显示纯文本”可临时查看。")));
                return;
            }
            if (detail.Kind == "text" && toggle.IsChecked != true && detail.RichContent is not null && detail.SubKind == "rtf")
            {
                try
                {
                    using var stream = new MemoryStream(Encoding.UTF8.GetBytes(detail.RichContent));
                    new TextRange(viewer.Document.ContentStart, viewer.Document.ContentEnd).Load(stream, DataFormats.Rtf);
                    return;
                }
                catch { }
            }
            if (detail.Kind == "text" && toggle.IsChecked != true && detail.RichContent is not null && detail.SubKind == "html")
            {
                viewer.Document = HtmlDocument(detail.RichContent);
                return;
            }
            var content = detail.Kind == "files"
                ? string.Join(Environment.NewLine, JsonSerializer.Deserialize<string[]>(detail.Content) ?? [])
                : detail.Content;
            viewer.Document.Blocks.Add(new Paragraph(new Run(content)));
        }

        toggle.Checked += (_, _) => Render();
        toggle.Unchecked += (_, _) => Render();
        Render();
        return window;
    }

    private static FlowDocument HtmlDocument(string html)
    {
        var document = new FlowDocument();
        var paragraph = new Paragraph();
        document.Blocks.Add(paragraph);
        var bold = false;
        var italic = false;
        var underline = false;

        foreach (Match token in Regex.Matches(html, "<[^>]+>|[^<]+", RegexOptions.Singleline))
        {
            var value = token.Value;
            if (value.StartsWith('<'))
            {
                var tag = value.Trim('<', '>', ' ', '/').Split(' ', StringSplitOptions.RemoveEmptyEntries).FirstOrDefault()?.ToLowerInvariant();
                var closing = value.StartsWith("</", StringComparison.Ordinal);
                if (tag is "br" or "p" or "div" or "li") paragraph.Inlines.Add(new LineBreak());
                if (tag is "b" or "strong") bold = !closing;
                if (tag is "i" or "em") italic = !closing;
                if (tag == "u") underline = !closing;
                continue;
            }
            var run = new Run(System.Net.WebUtility.HtmlDecode(value))
            {
                FontWeight = bold ? FontWeights.Bold : FontWeights.Normal,
                FontStyle = italic ? FontStyles.Italic : FontStyles.Normal,
                TextDecorations = underline ? TextDecorations.Underline : null
            };
            paragraph.Inlines.Add(run);
        }
        return document;
    }

    private static Window ListWindow(Window? owner, string title, double width, double height) => new()
    {
        Owner = owner,
        Title = title,
        Width = width,
        Height = height,
        MinWidth = 520,
        MinHeight = 340,
        WindowStartupLocation = owner is null ? WindowStartupLocation.CenterScreen : WindowStartupLocation.CenterOwner,
        Content = new DockPanel()
    };

    private static string FormatBytes(long bytes) =>
        bytes < 1024 ? $"{bytes} B"
        : bytes < 1024 * 1024 ? $"{bytes / 1024d:F1} KiB"
        : bytes < 1024L * 1024 * 1024 ? $"{bytes / 1024d / 1024d:F1} MiB"
        : $"{bytes / 1024d / 1024d / 1024d:F2} GiB";

    private static string FriendlyTime(string value) =>
        DateTimeOffset.TryParse(value, CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out var dt)
            ? dt.ToLocalTime().ToString("MM-dd HH:mm:ss")
            : value;

    private static void Error(Window owner, Exception ex) =>
        MessageBox.Show(owner, ex.Message, "PurePaste", MessageBoxButton.OK, MessageBoxImage.Error);

    private sealed record TransferDisplay(LiveTransferState Row)
    {
        public override string ToString()
        {
            var dir = Row.Direction == "upload" ? "上传" : "下载";
            var src = Row.SourceKind == "lan" ? "LAN" : "云端";
            var pct = (int)Math.Round(Row.Progress * 100);
            var err = string.IsNullOrWhiteSpace(Row.LastError) ? string.Empty : $" · {Row.LastError}";
            return $"{Row.State,-10} {dir}({src})　{pct,3}% ({Row.DoneChunks}/{Row.TotalChunks}块)　{FormatBytes(Row.PlaintextBytes)}　{Row.SyncKey[..Math.Min(8, Row.SyncKey.Length)]}{err}";
        }
    }

    private sealed record PeerDisplay(PeerRow Row, bool IsOnline)
    {
        public override string ToString()
        {
            var status = Row.IsRevoked ? "已撤销" : IsOnline ? "● 在线" : "○ 离线";
            return $"{status}　{Row.DeviceName}　{Row.Platform}　{Row.Host}:{Row.Port}　{Row.LastSeenAt}";
        }
    }

    private sealed record HubDeviceDisplay(HubDeviceItem Device)
    {
        public override string ToString() =>
            $"{(Device.Online ? "● 在线" : "○ 离线")}　{Device.DeviceName}　({Device.Platform} v{Device.AppVersion})　最后活跃 {FriendlyTime(Device.LastSeenAt)}　[{Device.DeviceId}]";
    }

    private sealed record GroupDisplay(ClipboardGroupRow Row)
    {
        public override string ToString() =>
            $"{Row.Icon}　{Row.Name}　{(Row.IsHidden ? "已隐藏" : "显示")}";
    }
}
