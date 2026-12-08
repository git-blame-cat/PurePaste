using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Markup;
using System.Windows.Media;
using System.Windows.Threading;
using Brush = System.Windows.Media.Brush;
using Color = System.Windows.Media.Color;
using PurePaste.Crypto;
using PurePaste.Platform;
using PurePaste.Storage;
using PurePaste.Sync;

namespace PurePaste.Views;

public static class ManagementWindows
{
    /// <summary>只读端到端解密云端剪贴板记录 + 云端设备 + 顶部状态与存储配额卡（登记本机/撤销设备仅位于「云端设备」Tab 内）。</summary>
    public static void ShowCloudStatus(App app, Window? owner)
    {
        var window = ListWindow(owner, "云端同步", 960, 680);
        var root = (DockPanel)window.Content;

        // 顶部状态与存储配额卡
        var quotaCard = new Border
        {
            Margin = new Thickness(16, 14, 16, 10),
            Padding = new Thickness(16, 12, 16, 12),
            CornerRadius = new CornerRadius(10),
            BorderThickness = new Thickness(1)
        };
        quotaCard.SetResourceReference(Border.BackgroundProperty, "CardBackgroundFillColorDefaultBrush");
        quotaCard.SetResourceReference(Border.BorderBrushProperty, "CardStrokeColorDefaultBrush");

        var quotaStack = new StackPanel();
        var topRow = new DockPanel();
        var topActions = new StackPanel { Orientation = Orientation.Horizontal };
        var reconnectBtn = new Button { Content = "重新连接", Margin = new Thickness(0, 0, 8, 0) };
        var refreshAllBtn = new Button { Content = "刷新" };
        topActions.Children.Add(reconnectBtn);
        topActions.Children.Add(refreshAllBtn);
        DockPanel.SetDock(topActions, Dock.Right);

        var titleStack = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        var statusHeadline = new TextBlock { Text = "云端同步", FontWeight = FontWeights.SemiBold, FontSize = 14, VerticalAlignment = VerticalAlignment.Center };
        var spacePill = BuildPill("我的同步空间", Color.FromArgb(0x18, 0x80, 0x80, 0x80), Color.FromRgb(0x6B, 0x72, 0x80));
        spacePill.Margin = new Thickness(8, 0, 0, 0);
        titleStack.Children.Add(statusHeadline);
        titleStack.Children.Add(spacePill);
        topRow.Children.Add(topActions);
        topRow.Children.Add(titleStack);

        var metaRow = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 6, 0, 10), VerticalAlignment = VerticalAlignment.Center };
        var serverVersionText = new TextBlock { Text = "连接后读取服务端版本", FontSize = 12, Opacity = 0.78, VerticalAlignment = VerticalAlignment.Center };
        var copyUrlBtn = new Button
        {
            Content = string.IsNullOrWhiteSpace(app.CurrentSettings.HubUrl) ? "未配置云端地址" : app.CurrentSettings.HubUrl,
            Margin = new Thickness(10, 0, 0, 0),
            Padding = new Thickness(8, 2, 8, 2),
            FontFamily = new FontFamily("Consolas"),
            FontSize = 11.5,
            ToolTip = "点击复制云端地址",
            Visibility = string.IsNullOrWhiteSpace(app.CurrentSettings.HubUrl) ? Visibility.Collapsed : Visibility.Visible
        };
        metaRow.Children.Add(serverVersionText);
        metaRow.Children.Add(copyUrlBtn);

        var storageHeader = new DockPanel();
        var storageTitle = new TextBlock { Text = "云端存储", FontWeight = FontWeights.Medium, FontSize = 12.5 };
        var storagePercent = new TextBlock { Text = "0%", FontFamily = new FontFamily("Consolas"), FontSize = 11.5, Opacity = 0.75 };
        DockPanel.SetDock(storagePercent, Dock.Right);
        storageHeader.Children.Add(storagePercent);
        storageHeader.Children.Add(storageTitle);

        var quotaBar = new ProgressBar { Height = 6, Minimum = 0, Maximum = 100, Value = 0, Margin = new Thickness(0, 6, 0, 6) };
        var quotaSummary = new TextBlock { Text = "正在读取云端状态…", FontSize = 11.5, Opacity = 0.76, TextWrapping = TextWrapping.Wrap };
        quotaStack.Children.Add(topRow);
        quotaStack.Children.Add(metaRow);
        quotaStack.Children.Add(storageHeader);
        quotaStack.Children.Add(quotaBar);
        quotaStack.Children.Add(quotaSummary);
        quotaCard.Child = quotaStack;
        DockPanel.SetDock(quotaCard, Dock.Top);
        root.Children.Add(quotaCard);

        var tabs = new TabControl { Margin = new Thickness(16, 0, 16, 16) };
        root.Children.Add(tabs);

        // Tab 1: 只读端到端解密云端剪贴板记录（严禁单条删除/清空按钮）
        var recordsContainer = new DockPanel { Margin = new Thickness(4, 8, 4, 4) };
        var readonlyHint = new TextBlock
        {
            Text = "云端记录为只读端到端解密视图；如需清空云端空间，请前往「设置 → 多端同步 → 安全与危险操作」。",
            FontSize = 12,
            Opacity = 0.68,
            Margin = new Thickness(4, 0, 4, 8),
            TextWrapping = TextWrapping.Wrap
        };
        DockPanel.SetDock(readonlyHint, Dock.Top);
        recordsContainer.Children.Add(readonlyHint);

        var loadMoreBtn = new Button
        {
            Content = "加载更多云端记录",
            Margin = new Thickness(0, 10, 0, 0),
            HorizontalAlignment = HorizontalAlignment.Center,
            Visibility = Visibility.Collapsed
        };
        DockPanel.SetDock(loadMoreBtn, Dock.Bottom);
        recordsContainer.Children.Add(loadMoreBtn);

        var recordsHost = new Grid();
        var recordsPanel = new StackPanel { Margin = new Thickness(2) };
        var recordsScroll = new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            Content = recordsPanel
        };
        var recordsLoading = BuildLoadingOverlay("正在加载并端到端解密云端记录…");
        recordsHost.Children.Add(recordsScroll);
        recordsHost.Children.Add(recordsLoading);
        recordsContainer.Children.Add(recordsHost);
        tabs.Items.Add(new TabItem { Header = "云端剪贴板记录", Content = recordsContainer });

        // Tab 2: 云端设备（登记本机与撤销设备仅位于此 Tab 内）
        var devicesContainer = new DockPanel { Margin = new Thickness(4, 8, 4, 4) };
        var deviceActions = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(4, 0, 4, 10) };
        var registerBtn = new Button { Content = "登记本机" };
        var revokeBtn = new Button { Content = "撤销选中设备", Margin = new Thickness(8, 0, 0, 0) };
        deviceActions.Children.Add(registerBtn);
        deviceActions.Children.Add(revokeBtn);
        DockPanel.SetDock(deviceActions, Dock.Top);
        devicesContainer.Children.Add(deviceActions);

        var devicesHost = new Grid();
        var deviceList = new ListBox
        {
            Background = Brushes.Transparent,
            BorderThickness = new Thickness(0),
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            ItemTemplate = ParseDataTemplate(DeviceItemTemplateXaml)
        };
        var devicesLoading = BuildLoadingOverlay("正在加载云端设备列表…");
        var devicesEmpty = BuildEmptyPlaceholder("Cloud", "暂无已登记的云端设备", "点击上方「登记本机」即可向云端注册当前设备。");
        devicesEmpty.Visibility = Visibility.Collapsed;
        devicesHost.Children.Add(deviceList);
        devicesHost.Children.Add(devicesEmpty);
        devicesHost.Children.Add(devicesLoading);
        devicesContainer.Children.Add(devicesHost);
        tabs.Items.Add(new TabItem { Header = "云端设备", Content = devicesContainer });

        long? nextBefore = null;
        var loadedRecords = new List<DecryptedCloudRecord>();

        void UpdateQuota(HubSpaceStatus? status)
        {
            if (status is null) return;
            var pct = status.MaxBytes > 0 ? Math.Min(100d, status.UsedBytes * 100d / status.MaxBytes) : 0d;
            quotaBar.Value = pct;
            storagePercent.Text = $"{Math.Round(pct):F0}%";
            var limitBytesText = status.MaxBytes > 0 ? FormatBytes(status.MaxBytes) : "不限";
            var limitItemsText = status.MaxItems > 0 ? $"{status.MaxItems}" : "不限";
            var retText = status.RetentionDays > 0 ? $"保留 {status.RetentionDays} 天" : "永久保留";
            quotaSummary.Text =
                $"已用 {FormatBytes(status.UsedBytes)} / {limitBytesText} · 记录 {status.ItemCount}/{limitItemsText} · 附件 {status.BlobCount} · {retText}";
        }

        UIElement BuildRecordCard(DecryptedCloudRecord rec)
        {
            var card = new Border
            {
                Margin = new Thickness(0, 0, 0, 8),
                Padding = new Thickness(14, 10, 14, 10),
                CornerRadius = new CornerRadius(9),
                BorderThickness = new Thickness(1)
            };
            card.SetResourceReference(Border.BackgroundProperty, "CardBackgroundFillColorDefaultBrush");
            card.SetResourceReference(Border.BorderBrushProperty, "CardStrokeColorDefaultBrush");

            var stack = new StackPanel();
            var top = new DockPanel { Margin = new Thickness(0, 0, 0, 6) };
            var leftPills = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            var kindText = rec.Kind switch { "image" => "图片", "files" => "文件", _ => rec.SubKind is "html" or "rtf" ? "富文本" : "文本" };
            leftPills.Children.Add(BuildPill(kindText, Color.FromArgb(0x22, 0x02, 0x84, 0xC7), Color.FromRgb(0x02, 0x84, 0xC7)));
            if (rec.IsPinned) leftPills.Children.Add(BuildPill("置顶", Color.FromArgb(0x22, 0x25, 0x63, 0xEB), Color.FromRgb(0x25, 0x63, 0xEB)));
            if (rec.IsFavorite) leftPills.Children.Add(BuildPill("收藏", Color.FromArgb(0x22, 0xD9, 0x77, 0x06), Color.FromRgb(0xD9, 0x77, 0x06)));
            if (rec.IsSensitive) leftPills.Children.Add(BuildPill("敏感", Color.FromArgb(0x22, 0xDC, 0x26, 0x26), Color.FromRgb(0xDC, 0x26, 0x26)));

            var meta = new TextBlock
            {
                Text = $"#{rec.Seq} · {rec.ContentDeviceName} ({rec.Platform}) · {FriendlyTime(rec.CreatedAt)} · {FormatBytes(rec.SizeBytes)}",
                HorizontalAlignment = HorizontalAlignment.Right,
                VerticalAlignment = VerticalAlignment.Center,
                FontSize = 11.5,
                Opacity = 0.72
            };
            DockPanel.SetDock(meta, Dock.Right);
            top.Children.Add(meta);
            top.Children.Add(leftPills);
            stack.Children.Add(top);

            if (!string.IsNullOrWhiteSpace(rec.Note))
            {
                var noteRow = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 0, 0, 4) };
                noteRow.Children.Add(new LucideIcon { Glyph = "NotebookPen", Size = 12, Margin = new Thickness(0, 0, 5, 0) });
                var noteText = new TextBlock { Text = rec.Note, FontSize = 11.5, FontWeight = FontWeights.Medium };
                noteText.SetResourceReference(TextBlock.ForegroundProperty, "AccentTextFillColorPrimaryBrush");
                noteRow.Children.Add(noteText);
                stack.Children.Add(noteRow);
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
                LineHeight = 19,
                Margin = new Thickness(0, 0, 0, 4)
            });

            if (rec.Kind == "image" && rec.ImageBlobAvailable)
            {
                var imgHolder = new StackPanel { Orientation = Orientation.Vertical, Margin = new Thickness(0, 4, 0, 0) };
                var loadBtn = new Button { Content = "加载加密图片预览", HorizontalAlignment = HorizontalAlignment.Left };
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
                            loadBtn.IsEnabled = true;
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
                recordsPanel.Children.Add(BuildEmptyPlaceholder("Cloud", "云端暂无可展示的剪贴板记录", "当有剪贴板条目同步至云端后，将在此处完成端到端解密并展示。"));
            }
            else
            {
                foreach (var rec in loadedRecords) recordsPanel.Children.Add(BuildRecordCard(rec));
            }
            loadMoreBtn.Visibility = nextBefore is > 0 ? Visibility.Visible : Visibility.Collapsed;
        }

        async Task LoadInitialAsync()
        {
            recordsLoading.Visibility = Visibility.Visible;
            devicesLoading.Visibility = Visibility.Visible;
            refreshAllBtn.IsEnabled = false;
            try
            {
                var syncState = await app.GetSyncStateAsync();
                var spaceTitle = string.IsNullOrWhiteSpace(syncState.SpaceName) ? "我的同步空间" : syncState.SpaceName;
                if (spacePill.Child is TextBlock pillText) pillText.Text = spaceTitle;
                var cloudConfigured = app.CurrentSettings.HubEnabled && !string.IsNullOrWhiteSpace(app.CurrentSettings.HubUrl);
                statusHeadline.Text = !cloudConfigured ? "未启用云端同步" : (app.IsHubConnected ? "云端已同步" : "正在等待重连…");
                copyUrlBtn.Content = app.CurrentSettings.HubUrl;
                copyUrlBtn.Visibility = cloudConfigured ? Visibility.Visible : Visibility.Collapsed;

                if (!cloudConfigured)
                {
                    serverVersionText.Text = "纯局域网模式下无需配置云端";
                    quotaSummary.Text = "在「设置 → 多端同步」中开启云端同步后，可查看云端存储与记录。";
                    recordsPanel.Children.Clear();
                    recordsPanel.Children.Add(BuildEmptyPlaceholder("CloudOff", "当前处于纯局域网模式", "未开启云端同步时，同一局域网设备仍可满速直连。"));
                    devicesEmpty.Visibility = Visibility.Visible;
                    return;
                }

                quotaSummary.Text = "正在加载云端状态与端到端解密记录…";
                try
                {
                    var health = await app.ValidateHubHealthAsync();
                    var ver = health.ServerVersion?.Trim();
                    serverVersionText.Text = string.IsNullOrWhiteSpace(ver)
                        ? "服务端版本未知 · 建议更新镜像"
                        : (ver.StartsWith("v", StringComparison.OrdinalIgnoreCase) ? $"服务端 {ver}" : $"服务端 v{ver}");
                }
                catch
                {
                    var cachedVer = app.HubServerVersion;
                    serverVersionText.Text = string.IsNullOrWhiteSpace(cachedVer)
                        ? (app.IsHubConnected ? "服务端版本未知 · 建议更新镜像" : "连接后读取服务端版本")
                        : (cachedVer.StartsWith("v", StringComparison.OrdinalIgnoreCase) ? $"服务端 {cachedVer}" : $"服务端 v{cachedVer}");
                }

                var devicesResp = await app.ListHubDevicesAsync();
                statusHeadline.Text = app.IsHubConnected ? "云端已同步" : "正在等待重连…";
                UpdateQuota(devicesResp.HubStatus);
                var devRows = (devicesResp.Devices ?? [])
                    .Select(d => new HubDeviceDisplay(d, string.Equals(d.DeviceId, app.Identity.DeviceId, StringComparison.OrdinalIgnoreCase)))
                    .ToArray();
                deviceList.ItemsSource = devRows;
                devicesEmpty.Visibility = devRows.Length == 0 ? Visibility.Visible : Visibility.Collapsed;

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
                recordsPanel.Children.Add(BuildEmptyPlaceholder("AlertTriangle", "无法连接云端服务", ex.Message));
            }
            finally
            {
                recordsLoading.Visibility = Visibility.Collapsed;
                devicesLoading.Visibility = Visibility.Collapsed;
                refreshAllBtn.IsEnabled = true;
            }
        }

        copyUrlBtn.Click += async (_, _) =>
        {
            if (string.IsNullOrWhiteSpace(app.CurrentSettings.HubUrl)) return;
            await app.CopyTextWithOriginAsync(app.CurrentSettings.HubUrl, "hub-url-copy");
            var old = copyUrlBtn.Content;
            copyUrlBtn.Content = "已复制云端地址";
            await Task.Delay(1500);
            if (window.IsVisible) copyUrlBtn.Content = old;
        };
        reconnectBtn.Click += (_, _) =>
        {
            app.ReconnectHubOnly();
            statusHeadline.Text = "正在重新连接云端…";
        };
        refreshAllBtn.Click += async (_, _) => await LoadInitialAsync();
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
        registerBtn.Click += async (_, _) =>
        {
            try
            {
                await app.RegisterHubDeviceAsync(typeof(App).Assembly.GetName().Version?.ToString(3) ?? "3.0.0");
                await LoadInitialAsync();
            }
            catch (Exception ex) { Error(window, ex); }
        };
        revokeBtn.Click += async (_, _) =>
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

        window.Loaded += async (_, _) => await LoadInitialAsync();
        window.Show();
    }

    public static void ShowGroupManager(App app, Window? owner)
    {
        var window = ListWindow(owner, "自定义分组管理", 680, 480);
        var root = (DockPanel)window.Content;

        var topBar = new DockPanel { Margin = new Thickness(16, 14, 16, 10) };
        var titleHint = new TextBlock
        {
            Text = "自定义分组会在剪贴板顶部标签栏展示，并通过端到端同步到所有设备。",
            FontSize = 12.5,
            Opacity = 0.75,
            VerticalAlignment = VerticalAlignment.Center,
            TextWrapping = TextWrapping.Wrap
        };
        var addBtn = new Button { Content = "新建分组", Margin = new Thickness(12, 0, 0, 0) };
        addBtn.SetResourceReference(FrameworkElement.StyleProperty, "AccentButtonStyle");
        DockPanel.SetDock(addBtn, Dock.Right);
        topBar.Children.Add(addBtn);
        topBar.Children.Add(titleHint);
        DockPanel.SetDock(topBar, Dock.Top);
        root.Children.Add(topBar);

        var host = new Grid { Margin = new Thickness(16, 0, 16, 16) };
        var scroll = new ScrollViewer { VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        var itemsPanel = new StackPanel();
        scroll.Content = itemsPanel;
        var loading = BuildLoadingOverlay("正在加载分组…");
        var emptyState = BuildEmptyPlaceholder("FolderOpen", "还没有自定义分组", "点击右上角「新建分组」可创建常用片段、代码或工作专属分组。");
        emptyState.Visibility = Visibility.Collapsed;
        host.Children.Add(scroll);
        host.Children.Add(emptyState);
        host.Children.Add(loading);
        root.Children.Add(host);

        IReadOnlyList<ClipboardGroupRow> groups = [];

        async Task SaveGroupAsync(ClipboardGroupRow? current, string name, string icon, bool hidden, int sortOrder)
        {
            var now = Rfc3339Milliseconds.Now();
            var id = current?.Id ?? Uuid7.NewString();
            var createdAt = current?.CreatedAt ?? now;
            await app.Mutations.UpsertGroupAsync(
                new GroupUpsertInput(id, name, icon, hidden, sortOrder, createdAt, now));
            app.SignalSync();
        }

        async Task LoadAsync()
        {
            try
            {
                groups = await app.UiStore.GetGroupsAsync();
                loading.Visibility = Visibility.Collapsed;
                itemsPanel.Children.Clear();
                emptyState.Visibility = groups.Count == 0 ? Visibility.Visible : Visibility.Collapsed;

                for (var i = 0; i < groups.Count; i++)
                {
                    var row = groups[i];
                    var idx = i;
                    itemsPanel.Children.Add(BuildGroupRowCard(
                        row,
                        canMoveUp: idx > 0,
                        canMoveDown: idx < groups.Count - 1,
                        onMoveUp: async () =>
                        {
                            var prev = groups[idx - 1];
                            await SaveGroupAsync(row, row.Name, row.Icon, row.IsHidden, idx - 1);
                            await SaveGroupAsync(prev, prev.Name, prev.Icon, prev.IsHidden, idx);
                            await LoadAsync();
                        },
                        onMoveDown: async () =>
                        {
                            var next = groups[idx + 1];
                            await SaveGroupAsync(row, row.Name, row.Icon, row.IsHidden, idx + 1);
                            await SaveGroupAsync(next, next.Name, next.Icon, next.IsHidden, idx);
                            await LoadAsync();
                        },
                        onEdit: async () =>
                        {
                            var edited = DialogSupport.PromptGroupEditor(window, "编辑分组", row);
                            if (edited is null) return;
                            await SaveGroupAsync(row, edited.Value.Name, edited.Value.Icon, edited.Value.IsHidden, row.SortOrder);
                            await LoadAsync();
                        },
                        onToggleHidden: async () =>
                        {
                            await SaveGroupAsync(row, row.Name, row.Icon, !row.IsHidden, row.SortOrder);
                            await LoadAsync();
                        },
                        onDelete: async () =>
                        {
                            if (MessageBox.Show(window, $"确定删除分组“{row.Name}”吗？分组内的剪贴板条目不会被删除。", "删除分组", MessageBoxButton.YesNo, MessageBoxImage.Warning) != MessageBoxResult.Yes)
                                return;
                            await app.Mutations.DeleteGroupAsync(row.Id);
                            await LoadAsync();
                        }));
                }
                app.RefreshDock();
            }
            catch (Exception ex)
            {
                loading.Visibility = Visibility.Collapsed;
                Error(window, ex);
            }
        }

        addBtn.Click += async (_, _) =>
        {
            var created = DialogSupport.PromptGroupEditor(window, "新建分组");
            if (created is null) return;
            try
            {
                await SaveGroupAsync(null, created.Value.Name, created.Value.Icon, created.Value.IsHidden, groups.Count);
                await LoadAsync();
            }
            catch (Exception ex) { Error(window, ex); }
        };

        window.Loaded += async (_, _) => await LoadAsync();
        window.Show();
    }

    private static UIElement BuildGroupRowCard(
        ClipboardGroupRow row,
        bool canMoveUp,
        bool canMoveDown,
        Func<Task> onMoveUp,
        Func<Task> onMoveDown,
        Func<Task> onEdit,
        Func<Task> onToggleHidden,
        Func<Task> onDelete)
    {
        var card = new Border
        {
            CornerRadius = new CornerRadius(8),
            BorderThickness = new Thickness(1),
            Padding = new Thickness(12, 8, 12, 8),
            Margin = new Thickness(0, 0, 0, 8)
        };
        card.SetResourceReference(Border.BackgroundProperty, "CardBackgroundFillColorDefaultBrush");
        card.SetResourceReference(Border.BorderBrushProperty, "CardStrokeColorDefaultBrush");

        var dock = new DockPanel();

        var actions = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        var upBtn = new Button { Width = 30, Height = 28, Padding = new Thickness(0), ToolTip = "上移", IsEnabled = canMoveUp, Content = new LucideIcon { Glyph = "ChevronUp", Size = 14 } };
        var downBtn = new Button { Width = 30, Height = 28, Padding = new Thickness(0), Margin = new Thickness(4, 0, 0, 0), ToolTip = "下移", IsEnabled = canMoveDown, Content = new LucideIcon { Glyph = "ChevronDown", Size = 14 } };
        var editBtn = new Button { Content = "编辑", Margin = new Thickness(8, 0, 0, 0) };
        var toggleBtn = new Button { Content = row.IsHidden ? "显示" : "隐藏", Margin = new Thickness(6, 0, 0, 0) };
        var delBtn = new Button { Content = "删除", Margin = new Thickness(6, 0, 0, 0), Foreground = FrozenBrush(Color.FromRgb(0xDC, 0x26, 0x26)) };

        upBtn.Click += async (_, _) => await onMoveUp();
        downBtn.Click += async (_, _) => await onMoveDown();
        editBtn.Click += async (_, _) => await onEdit();
        toggleBtn.Click += async (_, _) => await onToggleHidden();
        delBtn.Click += async (_, _) => await onDelete();

        foreach (var b in new[] { upBtn, downBtn, editBtn, toggleBtn, delBtn }) actions.Children.Add(b);
        DockPanel.SetDock(actions, Dock.Right);
        dock.Children.Add(actions);

        var left = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        var iconBadge = new Border
        {
            Width = 34,
            Height = 34,
            CornerRadius = new CornerRadius(8),
            Margin = new Thickness(0, 0, 12, 0),
            Background = GroupAccentBackground(row.Icon),
            Child = new TextBlock
            {
                Text = string.IsNullOrWhiteSpace(row.Icon) ? "📋" : row.Icon,
                FontSize = 16,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center
            }
        };
        left.Children.Add(iconBadge);

        var textStack = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        var titleRow = new StackPanel { Orientation = Orientation.Horizontal };
        titleRow.Children.Add(new TextBlock { Text = row.Name, FontWeight = FontWeights.SemiBold, FontSize = 13.5, VerticalAlignment = VerticalAlignment.Center });
        titleRow.Children.Add(BuildPill(
            row.IsHidden ? "已隐藏" : "顶部显示",
            row.IsHidden ? Color.FromArgb(0x20, 0x80, 0x80, 0x80) : Color.FromArgb(0x22, 0x16, 0xA3, 0x4A),
            row.IsHidden ? Color.FromRgb(0x6B, 0x72, 0x80) : Color.FromRgb(0x16, 0xA3, 0x4A)));
        textStack.Children.Add(titleRow);
        left.Children.Add(textStack);

        dock.Children.Add(left);
        card.Child = dock;
        return card;
    }

    private static Brush GroupAccentBackground(string icon)
    {
        var hash = Math.Abs(StringComparer.Ordinal.GetHashCode(icon ?? string.Empty));
        Color[] palette =
        [
            Color.FromArgb(0x24, 0x02, 0x84, 0xC7),
            Color.FromArgb(0x24, 0x16, 0xA3, 0x4A),
            Color.FromArgb(0x24, 0xD9, 0x77, 0x06),
            Color.FromArgb(0x24, 0x7C, 0x3A, 0xED),
            Color.FromArgb(0x24, 0xE1, 0x1D, 0x48),
            Color.FromArgb(0x24, 0x0D, 0x94, 0x88),
        ];
        return FrozenBrush(palette[hash % palette.Length]);
    }

    private static Border BuildPill(string text, Color bg, Color fg) => new()
    {
        CornerRadius = new CornerRadius(10),
        Padding = new Thickness(7, 1.5, 7, 1.5),
        Margin = new Thickness(6, 0, 0, 0),
        Background = FrozenBrush(bg),
        VerticalAlignment = VerticalAlignment.Center,
        Child = new TextBlock
        {
            Text = text,
            FontSize = 11,
            FontWeight = FontWeights.SemiBold,
            Foreground = FrozenBrush(fg)
        }
    };

    private static UIElement BuildLoadingOverlay(string text)
    {
        var panel = new StackPanel
        {
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center
        };
        panel.Children.Add(new ProgressBar { IsIndeterminate = true, Width = 180, Height = 4, Margin = new Thickness(0, 0, 0, 10) });
        panel.Children.Add(new TextBlock { Text = text, FontSize = 12.5, Opacity = 0.75, HorizontalAlignment = HorizontalAlignment.Center });
        return panel;
    }

    private static UIElement BuildEmptyPlaceholder(string glyph, string title, string subtitle)
    {
        var panel = new StackPanel
        {
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(24)
        };
        panel.Children.Add(new LucideIcon { Glyph = glyph, Size = 32, Opacity = 0.45, Margin = new Thickness(0, 0, 0, 10) });
        panel.Children.Add(new TextBlock { Text = title, FontSize = 14, FontWeight = FontWeights.SemiBold, HorizontalAlignment = HorizontalAlignment.Center, Opacity = 0.85 });
        panel.Children.Add(new TextBlock { Text = subtitle, FontSize = 12, Opacity = 0.65, TextWrapping = TextWrapping.Wrap, TextAlignment = TextAlignment.Center, MaxWidth = 420, Margin = new Thickness(0, 6, 0, 0) });
        return panel;
    }

    private static DataTemplate ParseDataTemplate(string xaml) =>
        (DataTemplate)XamlReader.Parse(xaml);

    private const string DeviceItemTemplateXaml = """
        <DataTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
                      xmlns:local="clr-namespace:PurePaste.Views;assembly=PurePaste">
            <Border CornerRadius="8" BorderThickness="1" Padding="12,10" Margin="0,0,0,8"
                    Background="{DynamicResource CardBackgroundFillColorDefaultBrush}"
                    BorderBrush="{DynamicResource CardStrokeColorDefaultBrush}">
                <DockPanel>
                    <local:LucideIcon DockPanel.Dock="Left" Glyph="{Binding PlatformGlyph}" Size="20" Margin="0,0,12,0" VerticalAlignment="Center" />
                    <StackPanel DockPanel.Dock="Right" HorizontalAlignment="Right" VerticalAlignment="Center">
                        <TextBlock Text="{Binding RightTopText}" FontFamily="Consolas" FontSize="11.5" Opacity="0.75" HorizontalAlignment="Right" />
                        <TextBlock Text="{Binding RightBottomText}" FontFamily="Consolas" FontSize="11" Opacity="0.6" HorizontalAlignment="Right" Margin="0,2,0,0" />
                    </StackPanel>
                    <StackPanel VerticalAlignment="Center">
                        <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
                            <TextBlock Text="{Binding Name}" FontWeight="SemiBold" FontSize="13.5" VerticalAlignment="Center" />
                            <Border CornerRadius="10" Padding="7,1.5" Margin="8,0,0,0" Background="{Binding StatusBgBrush}" VerticalAlignment="Center">
                                <TextBlock Text="{Binding StatusLabel}" FontSize="11" FontWeight="SemiBold" Foreground="{Binding StatusFgBrush}" />
                            </Border>
                            <Border CornerRadius="10" Padding="7,1.5" Margin="6,0,0,0" Background="#220284C7" Visibility="{Binding SelfBadgeVisibility}" VerticalAlignment="Center">
                                <TextBlock Text="本机" FontSize="11" FontWeight="SemiBold" Foreground="#0284C7" />
                            </Border>
                        </StackPanel>
                        <TextBlock Text="{Binding Subtitle}" FontSize="11.5" Opacity="0.68" Margin="0,3,0,0" />
                    </StackPanel>
                </DockPanel>
            </Border>
        </DataTemplate>
        """;

    private static Window ListWindow(Window? owner, string title, double width, double height)
    {
        var window = new Window
        {
            Owner = owner,
            Title = title,
            Width = width,
            Height = height,
            MinWidth = 540,
            MinHeight = 360,
            WindowStartupLocation = owner is null ? WindowStartupLocation.CenterScreen : WindowStartupLocation.CenterOwner,
            Content = new DockPanel()
        };
        WindowMaterialService.AttachMica(window);
        return window;
    }

    private static Brush FrozenBrush(Color color) => UiHelpers.FrozenBrush(color);
    private static string PlatformToGlyph(string platform) => UiHelpers.PlatformToGlyph(platform);
    private static string FormatBytes(long bytes) => UiHelpers.FormatBytes(bytes);
    private static string FriendlyTime(string? value) => UiHelpers.FriendlyTime(value);

    private static void Error(Window owner, Exception ex) =>
        MessageBox.Show(owner, ex.Message, "PurePaste", MessageBoxButton.OK, MessageBoxImage.Error);

    public sealed record HubDeviceDisplay(HubDeviceItem Device, bool IsSelf)
    {
        public string Name => Device.DeviceName;
        public string PlatformGlyph => PlatformToGlyph(Device.Platform);
        public string StatusLabel => Device.Online ? "● 在线" : "○ 离线";
        public Brush StatusBgBrush => FrozenBrush(Device.Online ? Color.FromArgb(0x22, 0x16, 0xA3, 0x4A) : Color.FromArgb(0x20, 0x80, 0x80, 0x80));
        public Brush StatusFgBrush => FrozenBrush(Device.Online ? Color.FromRgb(0x16, 0xA3, 0x4A) : Color.FromRgb(0x6B, 0x72, 0x80));
        public Visibility SelfBadgeVisibility => IsSelf ? Visibility.Visible : Visibility.Collapsed;
        public string Subtitle
        {
            get
            {
                var p = Device.Platform.ToLowerInvariant() switch
                {
                    "macos" => "macOS",
                    "windows" => "Windows",
                    "android" => "Android",
                    _ => string.IsNullOrWhiteSpace(Device.Platform) ? "未知系统" : Device.Platform
                };
                if (string.IsNullOrWhiteSpace(Device.AppVersion)) return p;
                var v = Device.AppVersion.Trim();
                return v.StartsWith("v", StringComparison.OrdinalIgnoreCase) ? $"{p} · {v}" : $"{p} · v{v}";
            }
        }
        public string RightTopText => $"最后活跃 {FriendlyTime(Device.LastSeenAt)}";
        public string RightBottomText => Device.DeviceId;
    }
}
