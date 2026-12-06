using System.Diagnostics;
using System.Reflection;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media.Imaging;
using PurePaste.Platform;
using PurePaste.Storage;
using PurePaste.Sync;
using PurePaste.Update;
using QRCoder;

namespace PurePaste.Views;

public partial class SettingsWindow : Window
{
    private readonly App _app;
    private readonly WindowsUiStore _store;
    private RuntimeSettings _settings;
    private WindowsUpdateInfo? _availableUpdate;

    public SettingsWindow(App app, WindowsUiStore store, RuntimeSettings settings)
    {
        _app = app;
        _store = store;
        _settings = settings;
        InitializeComponent();
        LoadSettings(settings);
        Loaded += async (_, _) =>
        {
            await RefreshHubTokenHandoffAsync();
            await RefreshStorageAsync();
            await RefreshPairingPayloadAsync();
            RefreshNearby();
        };
    }

    private void NavRail_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!IsLoaded) return;
        var pages = new FrameworkElement[]
        {
            PageGeneral, PageShortcuts, PageClipboard, PageBehavior, PageStorage, PageSync, PageAbout
        };
        var idx = Math.Clamp(NavRail.SelectedIndex, 0, pages.Length - 1);
        for (var i = 0; i < pages.Length; i++)
            pages[i].Visibility = i == idx ? Visibility.Visible : Visibility.Collapsed;
    }

    private void LoadSettings(RuntimeSettings value)
    {
        RunAtStartup.IsChecked = value.RunAtStartup;
        RunAsAdmin.IsChecked = value.RunAsAdmin;
        ShowTrayIcon.IsChecked = value.ShowTrayIcon;
        ShowTaskbarIcon.IsChecked = value.ShowTaskbarIcon;
        Select(WindowPosition, value.WindowPosition);
        FocusSearch.IsChecked = value.FocusSearchOnOpen;
        ClearSearch.IsChecked = value.ClearSearchOnHide;
        OpenShortcut.Text = value.OpenShortcut;
        SettingsShortcut.Text = value.SettingsShortcut;
        TakeOverWinV.IsChecked = value.TakeOverWinV;
        CaptureText.IsChecked = value.CaptureText;
        CaptureHtml.IsChecked = value.CaptureHtml;
        CaptureRtf.IsChecked = value.CaptureRtf;
        CaptureImage.IsChecked = value.CaptureImage;
        CaptureFiles.IsChecked = value.CaptureFiles;
        CaptureOrder.Text = string.Join('、', value.CaptureOrder);
        TextLimitMb.Text = value.TextLimitMb.ToString();
        ImageLimitMb.Text = value.ImageLimitMb.ToString();
        IgnorePasswordManagers.IsChecked = value.IgnorePasswordManagers;
        CollectSecrets.IsChecked = value.CollectSecrets;
        RedactSecrets.IsChecked = value.RedactSecrets;
        SyncSensitive.IsChecked = value.SyncSensitive;
        IgnoredApps.Text = string.Join(Environment.NewLine, value.IgnoredApplications);
        Select(ClickAction, value.ClickAction);
        Select(MiddleClick, value.MiddleClickAction);
        CopyPlain.IsChecked = value.CopyPlain;
        CopyThenHide.IsChecked = value.CopyThenHideWindow;
        PastePlain.IsChecked = value.PastePlain;
        PasteFilesAsPath.IsChecked = value.PasteFilesAsPath;
        HoverPreview.IsChecked = value.HoverPreview;
        Select(HoverDelay, value.HoverPreviewDelayMs.ToString());
        SpacePreview.IsChecked = value.SpacePreview;
        OriginalPreview.IsChecked = value.ShowOriginalPreview;
        AutoFavorite.IsChecked = value.AutoFavorite;
        UpdateOnReuse.IsChecked = value.UpdateOnReuse;
        AlwaysActions.IsChecked = value.AlwaysShowCardActions;
        CopySound.IsChecked = value.CopySound;
        CardActions.Text = string.Join(Environment.NewLine, value.CardActions);
        FileItemLimit.Text = value.FileCardItemLimit.ToString();
        Select(DefaultSort, value.DefaultSort);
        ConfirmDelete.IsChecked = value.ConfirmDelete;
        DeleteFavorites.IsChecked = value.DeleteFavoriteItems;
        FavoriteScopeOnly.IsChecked = value.DeleteFavoriteItemsOnlyInFavoriteGroup;
        DeletePinned.IsChecked = value.DeletePinnedItems;
        RetentionValue.Text = value.RetentionValue.ToString();
        Select(RetentionUnit, value.RetentionUnit);
        MaxCount.Text = value.MaxCount.ToString();
        QuotaMb.Text = (value.LocalQuotaBytes / 1024L / 1024L).ToString();
        TriggerPercent.Text = value.QuotaTriggerPercent.ToString("0.##");
        TargetPercent.Text = value.QuotaTargetPercent.ToString("0.##");
        LanEnabled.IsChecked = value.LanEnabled;
        HubEnabled.IsChecked = value.HubEnabled;
        AutoWriteClipboard.IsChecked = value.AutoWriteClipboard;
        AutoUploadMb.Text = value.AutoUploadMb.ToString();
        AutoDownloadMb.Text = value.AutoDownloadMb.ToString();
        HubUrl.Text = value.HubUrl ?? string.Empty;
        HubTlsSpkiPin.Text = value.HubTlsSpkiPin ?? string.Empty;
        AutoCheckUpdates.IsChecked = value.AutoCheckUpdates;
        Select(UpdateFrequency, value.UpdateFrequency);
        Prerelease.IsChecked = value.ReceivePrerelease;
        ManifestUrl.Text = value.UpdateManifestUrl ?? string.Empty;
        VersionText.Text = $"版本 {Assembly.GetEntryAssembly()?.GetName().Version?.ToString(3) ?? "3.0.0"} · Windows 原生 (.NET 10)";
    }

    private RuntimeSettings ReadSettings()
    {
        var order = Lines(CaptureOrder.Text.Replace('、', '\n').Replace(',', '\n'));
        var actions = Lines(CardActions.Text).Take(12).ToArray();
        if (order.Length == 0) throw new InvalidDataException("采集优先级不能为空。");
        if (actions.Length == 0) throw new InvalidDataException("至少保留一个卡片动作。");
        var allowedOrder = new HashSet<string>(["文件", "图片", "HTML", "RTF", "纯文本"], StringComparer.Ordinal);
        if (order.Any(value => !allowedOrder.Contains(value)))
            throw new InvalidDataException("采集优先级仅允许：文件、图片、HTML、RTF、纯文本。");
        var allowedActions = new HashSet<string>(
            ["复制", "粘贴", "纯文本粘贴", "粘贴路径", "复制纯文本", "打开链接", "发邮件", "资源管理器", "备注", "收藏", "置顶", "删除"],
            StringComparer.Ordinal);
        if (actions.Any(value => !allowedActions.Contains(value)))
            throw new InvalidDataException("卡片动作包含不支持的名称。");

        var quotaMb = Number(QuotaMb, 0, int.MaxValue);
        var trigger = DecimalNumber(TriggerPercent, 1, 100);
        var target = DecimalNumber(TargetPercent, 1, 100);
        if (target >= trigger) throw new InvalidDataException("配额清理目标必须小于触发百分比。");

        var manifest = EmptyToNull(ManifestUrl.Text);
        if (manifest is not null && (!Uri.TryCreate(manifest, UriKind.Absolute, out var manifestUri) || manifestUri.Scheme != Uri.UriSchemeHttps))
            throw new InvalidDataException("更新清单必须是 HTTPS 地址。");
        var hub = EmptyToNull(HubUrl.Text);
        if (hub is not null && (!Uri.TryCreate(hub, UriKind.Absolute, out var hubUri) || hubUri.Scheme != Uri.UriSchemeHttps))
            throw new InvalidDataException("Hub 必须是 HTTPS 地址。");
        var hubPin = EmptyToNull(HubTlsSpkiPin.Text);
        if (hubPin is not null && !DeviceCertificateStore.IsCanonicalPin(hubPin, out _))
            throw new InvalidDataException("Hub 证书指纹格式无效（需 32 字节 Base64URL SPKI 指纹）。");

        var openShortcut = Shortcut(OpenShortcut.Text);
        var settingsShortcut = Shortcut(SettingsShortcut.Text);
        if (openShortcut == settingsShortcut)
            throw new InvalidDataException("唤起剪贴板与打开设置不能使用同一个全局快捷键。");

        // Merge onto latest app settings so background DockHeight/Hub changes aren't overwritten.
        return _app.CurrentSettings with
        {
            RunAtStartup = Checked(RunAtStartup),
            RunAsAdmin = Checked(RunAsAdmin),
            ShowTrayIcon = Checked(ShowTrayIcon),
            ShowTaskbarIcon = Checked(ShowTaskbarIcon),
            WindowPosition = Selected(WindowPosition),
            FocusSearchOnOpen = Checked(FocusSearch),
            ClearSearchOnHide = Checked(ClearSearch),
            OpenShortcut = openShortcut,
            SettingsShortcut = settingsShortcut,
            TakeOverWinV = Checked(TakeOverWinV),
            CaptureText = Checked(CaptureText),
            CaptureHtml = Checked(CaptureHtml),
            CaptureRtf = Checked(CaptureRtf),
            CaptureImage = Checked(CaptureImage),
            CaptureFiles = Checked(CaptureFiles),
            CaptureOrder = order,
            TextLimitMb = Number(TextLimitMb, 0, 1024),
            ImageLimitMb = Number(ImageLimitMb, 0, 10240),
            IgnorePasswordManagers = Checked(IgnorePasswordManagers),
            CollectSecrets = Checked(CollectSecrets),
            RedactSecrets = Checked(RedactSecrets),
            SyncSensitive = Checked(SyncSensitive),
            IgnoredApplications = Lines(IgnoredApps.Text),
            ClickAction = Selected(ClickAction),
            MiddleClickAction = Selected(MiddleClick),
            CopyPlain = Checked(CopyPlain),
            CopyThenHideWindow = Checked(CopyThenHide),
            PastePlain = Checked(PastePlain),
            PasteFilesAsPath = Checked(PasteFilesAsPath),
            HoverPreview = Checked(HoverPreview),
            HoverPreviewDelayMs = int.Parse(Selected(HoverDelay)),
            SpacePreview = Checked(SpacePreview),
            ShowOriginalPreview = Checked(OriginalPreview),
            AutoFavorite = Checked(AutoFavorite),
            UpdateOnReuse = Checked(UpdateOnReuse),
            AlwaysShowCardActions = Checked(AlwaysActions),
            CopySound = Checked(CopySound),
            CardActions = actions,
            FileCardItemLimit = Number(FileItemLimit, 1, 100),
            DefaultSort = Selected(DefaultSort),
            ConfirmDelete = Checked(ConfirmDelete),
            DeleteFavoriteItems = Checked(DeleteFavorites),
            DeleteFavoriteItemsOnlyInFavoriteGroup = Checked(FavoriteScopeOnly),
            DeletePinnedItems = Checked(DeletePinned),
            RetentionValue = Number(RetentionValue, 0, 100000),
            RetentionUnit = Selected(RetentionUnit),
            MaxCount = Number(MaxCount, 0, 10_000_000),
            LocalQuotaBytes = quotaMb == 0 ? 0 : quotaMb * 1024L * 1024L,
            QuotaTriggerPercent = trigger,
            QuotaTargetPercent = target,
            LanEnabled = Checked(LanEnabled),
            HubEnabled = Checked(HubEnabled),
            AutoWriteClipboard = Checked(AutoWriteClipboard),
            AutoUploadMb = Number(AutoUploadMb, 0, 102400),
            AutoDownloadMb = Number(AutoDownloadMb, 0, 102400),
            HubUrl = hub,
            HubTlsSpkiPin = hubPin,
            AutoCheckUpdates = Checked(AutoCheckUpdates),
            UpdateFrequency = Selected(UpdateFrequency),
            ReceivePrerelease = Checked(Prerelease),
            UpdateManifestUrl = manifest
        };
    }

    private void Cancel_Click(object sender, RoutedEventArgs e) => Close();

    private async void Save_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            var next = ReadSettings();
            if (next.HubEnabled && HubToken.Password.Length > 0)
            {
                if (next.HubUrl is null) throw new InvalidDataException("请先填写 Hub HTTPS 地址。");
                await _app.ConfigureHubAsync(new Uri(next.HubUrl), HubToken.Password, next.HubTlsSpkiPin);
            }
            await _app.ApplySettingsAsync(next);
            _settings = next;
            if (next.RunAsAdmin && !Win32Native.IsCurrentProcessElevated()
                && MessageBox.Show(this, "设置已保存。是否现在以管理员权限重启 PurePaste？", "权限交接", MessageBoxButton.YesNo, MessageBoxImage.Information) == MessageBoxResult.Yes
                && UacHandoffService.RestartElevated())
            {
                _app.ExitApplication();
            }
            Close();
        }
        catch (Exception ex)
        {
            Error(ex.Message);
        }
    }

    private async void RestartOnboarding_Click(object sender, RoutedEventArgs e) =>
        await _app.ShowOnboardingAsync(this);

    private void ResetSettings_Click(object sender, RoutedEventArgs e)
    {
        _settings = new RuntimeSettings { OnboardingCompleted = true };
        LoadSettings(_settings);
    }

    private async void RefreshStorage_Click(object sender, RoutedEventArgs e) => await RefreshStorageAsync();

    private async void CleanCaches_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            var count = await _store.CleanLocalCachesAsync();
            BitmapMemoryCache.Invalidate();
            await RefreshStorageAsync();
            MessageBox.Show(this, $"已清理 {count} 个缩略图或应用图标缓存文件。", "清理完成");
        }
        catch (Exception ex) { Error(ex.Message); }
    }

    private void OpenData_Click(object sender, RoutedEventArgs e) => OpenDirectory(_app.DataRoot);
    private void OpenLogs_Click(object sender, RoutedEventArgs e) => OpenDirectory(Path.Combine(_app.DataRoot, "logs"));

    private async void TestHub_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            if (HubToken.Password.Length > 0 && Uri.TryCreate(HubUrl.Text, UriKind.Absolute, out var uri))
                await _app.ConfigureHubAsync(uri, HubToken.Password, EmptyToNull(HubTlsSpkiPin.Text));
            await _app.ValidateHubHealthAsync();
            MessageBox.Show(this, "Hub 连接正常。", "连接测试", MessageBoxButton.OK, MessageBoxImage.Information);
        }
        catch (Exception ex) { Error(ex.Message); }
    }

    private void CloudManager_Click(object sender, RoutedEventArgs e) => _app.ShowCloudStatus(this);

    private async void ResetCloudSpace_Click(object sender, RoutedEventArgs e)
    {
        if (MessageBox.Show(
                this,
                "此操作将立即清空 Go Hub 上当前空间的全部密文记录与分块文件。\n\n• 不会删除本机或任何设备的本地历史；\n• 已清空的旧历史不会自动重新推回云端，仅后续新记录或手动点上传的卡片会同步到云端。\n\n确定继续吗？",
                "清空云端空间数据（第 1 步确认）",
                MessageBoxButton.YesNo,
                MessageBoxImage.Warning) != MessageBoxResult.Yes)
            return;

        if (MessageBox.Show(
                this,
                "请再次确认：清空后云端空间将完全置空且无法撤销。立即执行清空？",
                "清空云端空间数据（最终确认）",
                MessageBoxButton.YesNo,
                MessageBoxImage.Warning) != MessageBoxResult.Yes)
            return;

        try
        {
            await _app.ResetCloudSpaceAsync();
            MessageBox.Show(this, "云端空间数据已清空，所有客户端已同步重置云端状态。", "清空完成", MessageBoxButton.OK, MessageBoxImage.Information);
        }
        catch (Exception ex) { Error(ex.Message); }
    }

    private async void CopyNewHubToken_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            var handoff = await _app.ReadHubTokenHandoffAsync()
                ?? throw new InvalidOperationException("没有待交接的 Hub Token。");
            await _app.CopyHubTokenAsync(handoff.Token);
            HubTokenHandoffStatus.Text = $"第 {handoff.KeyEpoch} 轮的新 Hub Token 已复制。请更新 Hub 的 HUB_TOKEN 后，再点击完成交接。";
        }
        catch (Exception ex) { Error(ex.Message); }
    }

    private async void CompleteHubTokenHandoff_Click(object sender, RoutedEventArgs e)
    {
        if (MessageBox.Show(this, "请确认 Hub 的 HUB_TOKEN 已更新为新值。完成后只清除待交接提示，不会删除当前正在使用的 Token。", "完成 Hub Token 交接", MessageBoxButton.YesNo, MessageBoxImage.Question) != MessageBoxResult.Yes)
            return;
        try
        {
            _app.ClearHubTokenHandoff();
            await RefreshHubTokenHandoffAsync();
        }
        catch (Exception ex) { Error(ex.Message); }
    }

    private async void CopyPairing_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            if (!await RefreshPairingPayloadAsync()) return;
            await _app.CopyTextWithOriginAsync(PairingPayload.Text, "pairing-payload");
        }
        catch (Exception ex) { Error(ex.Message); }
    }

    private async void ShowQr_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            if (!await RefreshPairingPayloadAsync()) return;
            using var generator = new QRCodeGenerator();
            using var data = generator.CreateQrCode(PairingPayload.Text, QRCodeGenerator.ECCLevel.Q);
            var bytes = new PngByteQRCode(data).GetGraphic(8);
            var image = new BitmapImage();
            using var stream = new MemoryStream(bytes);
            image.BeginInit();
            image.CacheOption = BitmapCacheOption.OnLoad;
            image.StreamSource = stream;
            image.EndInit();
            image.Freeze();

            new Window
            {
                Owner = this,
                Title = "本机配对二维码",
                Width = 440,
                Height = 500,
                ResizeMode = ResizeMode.NoResize,
                WindowStartupLocation = WindowStartupLocation.CenterOwner,
                Content = new StackPanel
                {
                    Margin = new Thickness(20),
                    Children =
                    {
                        new Image { Source = image, Width = 360, Height = 360 },
                        new TextBlock
                        {
                            Text = "二维码不包含空间密钥或 Hub Token；配对时仍须双方核对 SAS 六位码。",
                            TextWrapping = TextWrapping.Wrap,
                            Margin = new Thickness(0, 12, 0, 0)
                        }
                    }
                }
            }.ShowDialog();
        }
        catch (Exception ex) { Error(ex.Message); }
    }

    private async void PairImport_Click(object sender, RoutedEventArgs e) =>
        await PairAsync(() => _app.ParsePairTarget(PairImport.Text));

    private void RefreshNearby_Click(object sender, RoutedEventArgs e) => RefreshNearby();

    private async void PairNearby_Click(object sender, RoutedEventArgs e)
    {
        if (NearbyDevices.SelectedItem is not NearbyPeerItem item)
        {
            Error("请先选择附近设备。");
            return;
        }
        try
        {
            var target = await _app.ResolvePairTargetAsync(item.Peer);
            await PairAsync(() => target);
        }
        catch (Exception ex) { Error(ex.Message); }
    }

    private void PeerManager_Click(object sender, RoutedEventArgs e) => _app.ShowLanStatus(this);

    private async void RotateKey_Click(object sender, RoutedEventArgs e)
    {
        if (MessageBox.Show(this, "将通过 POST /lan/v3/key-rotate 向所有已配对局域网设备分发新密钥，并在已配置 Hub 时执行 Epoch Cutover 清空旧纪元密文，随后原子切换本机密钥纪元。继续吗？", "轮换空间密钥", MessageBoxButton.YesNo, MessageBoxImage.Warning) != MessageBoxResult.Yes)
            return;
        try
        {
            var epoch = await _app.RotateKeysAsync(EmptyToNull(HubToken.Password));
            var handoff = await RefreshHubTokenHandoffAsync();
            MessageBox.Show(
                this,
                $"密钥轮换完成，当前纪元：{epoch}。" + (handoff is null ? string.Empty : "\n\n新 Hub Token 已受 DPAPI 保护并显示为待交接，请复制后更新 Hub 配置。"),
                "轮换完成");
            await RefreshPairingPayloadAsync();
        }
        catch (Exception ex) { Error(ex.Message); }
    }

    private async void CheckUpdate_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            if (_availableUpdate is not null)
            {
                UpdateProgress.Visibility = Visibility.Visible;
                var progress = new Progress<UpdateDownloadProgress>(value =>
                {
                    if (value.Percent is { } percent) UpdateProgress.Value = percent;
                    UpdateStatus.Text = $"正在下载 {FormatBytes(value.ReceivedBytes)}";
                });
                var file = await _app.UpdateClient.DownloadAsync(_availableUpdate, progress);
                if (_app.UpdateClient.Launch(_availableUpdate, file)) _app.ExitApplication();
                return;
            }
            var manifest = EmptyToNull(ManifestUrl.Text)
                ?? throw new InvalidDataException("请填写 Windows v3 更新清单 HTTPS 地址。");
            _availableUpdate = await _app.UpdateClient.CheckAsync(new Uri(manifest), Checked(Prerelease));
            UpdateStatus.Text = _availableUpdate is null
                ? "当前已是最新版本。"
                : $"发现版本 {_availableUpdate.VersionText}\n{_availableUpdate.Notes}\n再次点击将下载、校验 SHA-256，并交给安装器或安全替换当前单文件程序。";
        }
        catch (Exception ex) { Error(ex.Message); }
    }

    private void OpenGitHub_Click(object sender, RoutedEventArgs e) =>
        Process.Start(new ProcessStartInfo("https://github.com/git-blame-cat/PurePaste") { UseShellExecute = true });

    private async Task PairAsync(Func<PairTarget> targetFactory)
    {
        try
        {
            var target = targetFactory();
            var state = await _app.GetSyncStateAsync();
            var replace = MessageBox.Show(
                this,
                $"配对可能切换当前空间“{state.SpaceName}”，但不会删除本地历史。是否明确允许切换？",
                "空间冲突确认", MessageBoxButton.YesNo, MessageBoxImage.Warning) == MessageBoxResult.Yes;
            if (!replace) return;
            var outcome = await _app.PairAsync(
                target,
                (sas, _) => Dispatcher.InvokeAsync(() =>
                    MessageBox.Show(this, $"请与另一台设备核对六位码：\n\n{sas}\n\n两端完全一致吗？", "SAS 配对确认", MessageBoxButton.YesNo, MessageBoxImage.Question) == MessageBoxResult.Yes).Task,
                true);
            MessageBox.Show(this, $"已加入空间“{outcome.SpaceName}”，并配对设备“{outcome.PeerName}”。", "配对完成");
            await RefreshPairingPayloadAsync();
        }
        catch (Exception ex) { Error(ex.Message); }
    }

    private async Task RefreshStorageAsync()
    {
        try
        {
            var s = await _store.GetStorageSnapshotAsync();
            var quota = _app.CurrentSettings.LocalQuotaBytes;
            StorageBar.Value = quota > 0 ? Math.Min(100, s.TotalBytes * 100.0 / quota) : 0;
            var quotaLabel = quota > 0 ? $" / 配额 {FormatBytes(quota)}" : "（空间不限）";
            StorageDetails.Text =
                $"共 {s.ItemCount} 条记录 · 已占用 {FormatBytes(s.TotalBytes)}{quotaLabel}\n" +
                $"数据库 {FormatBytes(s.DatabaseBytes)} · 内容 {FormatBytes(s.ContentBytes)} · 缩略图 {FormatBytes(s.ThumbnailBytes)} · 云端预览 {FormatBytes(s.CloudPreviewBytes)} · 图标 {FormatBytes(s.AppIconBytes)}";
        }
        catch (Exception ex)
        {
            StorageDetails.Text = "统计失败：" + ex.Message;
        }
    }

    private async Task<bool> RefreshPairingPayloadAsync()
    {
        try
        {
            PairingPayload.Text = await _app.CreatePairingPayloadAsync();
            return true;
        }
        catch (Exception ex)
        {
            PairingPayload.Text = "暂不可用：" + ex.Message;
            return false;
        }
    }

    private void RefreshNearby()
    {
        NearbyDevices.ItemsSource = _app.GetNearbyPeers().Select(peer => new NearbyPeerItem(peer)).ToArray();
        NearbyDevices.DisplayMemberPath = nameof(NearbyPeerItem.Display);
    }

    private async Task<HubTokenHandoff?> RefreshHubTokenHandoffAsync()
    {
        var handoff = await _app.ReadHubTokenHandoffAsync();
        HubTokenHandoffPanel.Visibility = handoff is null ? Visibility.Collapsed : Visibility.Visible;
        if (handoff is not null)
            HubTokenHandoffStatus.Text = $"第 {handoff.KeyEpoch} 轮的新 Token 仍待写入 Hub 配置。关闭应用或重启后此状态仍会保留。";
        return handoff;
    }

    private static bool Checked(CheckBox box) => box.IsChecked == true;
    private static string[] Lines(string value) =>
        value.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)
            .Distinct(StringComparer.Ordinal).ToArray();
    private static string Selected(ComboBox box) => (box.SelectedItem as ComboBoxItem)?.Content?.ToString() ?? box.Text;

    private static void Select(ComboBox box, string value)
    {
        foreach (var item in box.Items.OfType<ComboBoxItem>())
        {
            if (string.Equals(item.Content?.ToString(), value, StringComparison.Ordinal))
            {
                box.SelectedItem = item;
                return;
            }
        }
        if (box.Items.Count > 0) box.SelectedIndex = 0;
    }

    private static int Number(TextBox box, int minimum, int maximum) =>
        int.TryParse(box.Text, out var value) && value >= minimum && value <= maximum
            ? value
            : throw new InvalidDataException($"“{box.Text}”不是有效范围 {minimum}–{maximum} 内的整数。");

    private static double DecimalNumber(TextBox box, double minimum, double maximum) =>
        double.TryParse(box.Text, out var value) && value >= minimum && value <= maximum
            ? value
            : throw new InvalidDataException($"“{box.Text}”不是有效百分比。");

    private static string Shortcut(string value) =>
        ParsedShortcut.TryParse(value, out var parsed)
            ? parsed.FormatCanonical()
            : throw new InvalidDataException("全局快捷键格式无效，示例：Alt+C 或 Ctrl+Shift+V。");

    private static string? EmptyToNull(string? value) => string.IsNullOrWhiteSpace(value) ? null : value.Trim();

    private static string FormatBytes(long value) =>
        value < 1024 ? $"{value} B"
        : value < 1024 * 1024 ? $"{value / 1024d:F1} KiB"
        : value < 1024L * 1024 * 1024 ? $"{value / 1024d / 1024d:F1} MiB"
        : $"{value / 1024d / 1024d / 1024d:F2} GiB";

    private void Error(string message) =>
        MessageBox.Show(this, message, "PurePaste", MessageBoxButton.OK, MessageBoxImage.Error);

    private static void OpenDirectory(string path)
    {
        Directory.CreateDirectory(path);
        Process.Start(new ProcessStartInfo("explorer.exe", $"\"{path}\"") { UseShellExecute = true });
    }

    private sealed record NearbyPeerItem(DiscoveredPeer Peer)
    {
        public string Display =>
            $"{Peer.Name} · {Peer.Platform} · {Peer.Host}:{Peer.Port} · 空间 {Peer.SpaceId[..Math.Min(8, Peer.SpaceId.Length)]}";
    }
}
