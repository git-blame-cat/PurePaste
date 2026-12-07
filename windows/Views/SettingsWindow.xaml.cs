using System.ComponentModel;
using System.Diagnostics;
using System.Reflection;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;
using Microsoft.Win32;
using PurePaste.Platform;
using PurePaste.Storage;
using PurePaste.Sync;
using PurePaste.Update;
using Brush = System.Windows.Media.Brush;
using Color = System.Windows.Media.Color;

namespace PurePaste.Views;

public partial class SettingsWindow : Window
{
    private const int MaxActiveCardActions = 6;
    private static readonly string[] AllCaptureOrderItems = ["文件", "图片", "HTML", "RTF", "纯文本"];
    private static readonly string[] AllCardActions =
    [
        "复制", "粘贴", "纯文本粘贴", "粘贴路径", "复制纯文本", "打开链接",
        "发邮件", "资源管理器", "备注", "收藏", "置顶", "删除"
    ];

    private readonly App _app;
    private readonly WindowsUiStore _store;
    private readonly DispatcherTimer _debounceTimer;
    private RuntimeSettings _settings;
    private WindowsUpdateInfo? _availableUpdate;
    private bool _loading;
    private string _openShortcutValue = "Alt+C";
    private string _settingsShortcutValue = "Alt+X";
    private Button? _recordingTarget;
    private List<string> _captureOrder = [];
    private List<string> _ignoredApps = [];
    private List<(string Name, bool Enabled)> _cardActionStates = [];

    public SettingsWindow(App app, WindowsUiStore store, RuntimeSettings settings)
    {
        _app = app;
        _store = store;
        _settings = settings;
        InitializeComponent();
        WindowMaterialService.AttachMica(this);

        _debounceTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(450) };
        _debounceTimer.Tick += async (_, _) =>
        {
            _debounceTimer.Stop();
            await CommitImmediateSettingsAsync();
        };

        LoadSettings(settings);

        _app.SyncStatusUpdated += OnAppSyncStatusUpdated;
        _app.SettingsChanged += OnAppSettingsChanged;
        Closing += OnWindowClosing;
        Closed += (_, _) =>
        {
            _debounceTimer.Stop();
            _app.SyncStatusUpdated -= OnAppSyncStatusUpdated;
            _app.SettingsChanged -= OnAppSettingsChanged;
        };

        Loaded += async (_, _) =>
        {
            HubToken.Text = await _app.ReadCurrentHubTokenAsync();
            await RefreshSyncOverviewAsync();
            await RefreshHubTokenHandoffAsync();
            await RefreshStorageAsync();
        };
    }

    private void OnAppSyncStatusUpdated()
    {
        if (!IsVisible) return;
        _ = Dispatcher.InvokeAsync(RefreshSyncOverviewAsync);
    }

    private void OnAppSettingsChanged(RuntimeSettings updated)
    {
        if (!IsVisible || _loading) return;
        _ = Dispatcher.InvokeAsync(async () =>
        {
            _settings = updated;
            _loading = true;
            try
            {
                LanEnabled.IsChecked = updated.LanEnabled;
                HubEnabled.IsChecked = updated.HubEnabled;
                HubUrl.Text = updated.HubUrl ?? string.Empty;
                HubTlsSpkiPin.Text = updated.HubTlsSpkiPin ?? string.Empty;
            }
            finally { _loading = false; }
            await RefreshSyncOverviewAsync();
        });
    }

    private async void OnWindowClosing(object? sender, CancelEventArgs e)
    {
        if (_debounceTimer.IsEnabled)
        {
            _debounceTimer.Stop();
            await CommitImmediateSettingsAsync();
        }
    }

    private void NavRail_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!IsLoaded) return;
        CancelShortcutRecording();
        var pages = new FrameworkElement[]
        {
            PageGeneral, PageClipboard, PageBehavior, PageStorage, PageSync, PageAbout
        };
        var idx = Math.Clamp(NavRail.SelectedIndex, 0, pages.Length - 1);
        for (var i = 0; i < pages.Length; i++)
            pages[i].Visibility = i == idx ? Visibility.Visible : Visibility.Collapsed;
        ContentScroller.ScrollToHome();
        if (idx == 4) _ = RefreshSyncOverviewAsync();
        if (idx == 3) _ = RefreshStorageAsync();
    }

    private void LoadSettings(RuntimeSettings value)
    {
        _loading = true;
        try
        {
            RunAtStartup.IsChecked = value.RunAtStartup;
            RunAsAdmin.IsChecked = value.RunAsAdmin;
            ShowTrayIcon.IsChecked = value.ShowTrayIcon;
            ShowTaskbarIcon.IsChecked = value.ShowTaskbarIcon;
            Select(WindowPosition, value.WindowPosition);
            FocusSearch.IsChecked = value.FocusSearchOnOpen;
            ClearSearch.IsChecked = value.ClearSearchOnHide;

            _openShortcutValue = value.OpenShortcut;
            _settingsShortcutValue = value.SettingsShortcut;
            OpenShortcutRecorder.Content = _openShortcutValue;
            SettingsShortcutRecorder.Content = _settingsShortcutValue;
            TakeOverWinV.IsChecked = value.TakeOverWinV;

            CaptureText.IsChecked = value.CaptureText;
            CaptureHtml.IsChecked = value.CaptureHtml;
            CaptureRtf.IsChecked = value.CaptureRtf;
            CaptureImage.IsChecked = value.CaptureImage;
            CaptureFiles.IsChecked = value.CaptureFiles;
            TextLimitMb.Text = value.TextLimitMb.ToString();
            ImageLimitMb.Text = value.ImageLimitMb.ToString();

            // 确保采集顺序始终包含全部 5 种格式
            _captureOrder = value.CaptureOrder
                .Where(x => AllCaptureOrderItems.Contains(x, StringComparer.Ordinal))
                .Distinct(StringComparer.Ordinal)
                .ToList();
            foreach (var item in AllCaptureOrderItems)
                if (!_captureOrder.Contains(item, StringComparer.Ordinal)) _captureOrder.Add(item);
            BindCaptureOrder();

            IgnorePasswordManagers.IsChecked = value.IgnorePasswordManagers;
            CollectSecrets.IsChecked = value.CollectSecrets;
            RedactSecrets.IsChecked = value.RedactSecrets;
            SyncSensitive.IsChecked = value.SyncSensitive;
            SyncSensitiveOnSyncTab.IsChecked = value.SyncSensitive;

            _ignoredApps = value.IgnoredApplications
                .Where(x => !string.IsNullOrWhiteSpace(x))
                .Select(x => x.Trim())
                .Distinct(StringComparer.OrdinalIgnoreCase)
                .ToList();
            BindIgnoredApps();

            Select(ClickAction, value.ClickAction);
            Select(MiddleClick, value.MiddleClickAction);
            CopyPlain.IsChecked = value.CopyPlain;
            CopyThenHide.IsChecked = value.CopyThenHideWindow;
            PastePlain.IsChecked = value.PastePlain;
            PasteFilesAsPath.IsChecked = value.PasteFilesAsPath;
            CopySound.IsChecked = value.CopySound;
            HoverPreview.IsChecked = value.HoverPreview;
            Select(HoverDelay, value.HoverPreviewDelayMs.ToString());
            SpacePreview.IsChecked = value.SpacePreview;
            OriginalPreview.IsChecked = value.ShowOriginalPreview;
            AutoFavorite.IsChecked = value.AutoFavorite;
            UpdateOnReuse.IsChecked = value.UpdateOnReuse;
            AlwaysActions.IsChecked = value.AlwaysShowCardActions;
            FileItemLimit.Text = value.FileCardItemLimit.ToString();
            Select(DefaultSort, value.DefaultSort);

            // 与 DockWindow 前 6 项上限严格对齐：已启用的放前面（最多 6 项），未启用的跟在后面
            var enabledOrdered = value.CardActions
                .Where(x => AllCardActions.Contains(x, StringComparer.Ordinal))
                .Distinct(StringComparer.Ordinal)
                .Take(MaxActiveCardActions)
                .ToList();
            if (enabledOrdered.Count == 0) enabledOrdered.Add("复制");
            _cardActionStates = enabledOrdered.Select(name => (name, true)).ToList();
            foreach (var act in AllCardActions)
                if (!enabledOrdered.Contains(act, StringComparer.Ordinal))
                    _cardActionStates.Add((act, false));
            BindCardActions();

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
            QuotaCheckMinutes.Text = value.QuotaCheckMinutes.ToString();
            CleanupIntervalHours.Text = value.CleanupIntervalHours.ToString();

            DeviceNameBox.Text = _app.Identity.DeviceName;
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

            UpdateDependentControlStates();
        }
        finally
        {
            _loading = false;
        }
    }

    private void UpdateDependentControlStates()
    {
        HoverDelay.IsEnabled = HoverPreview.IsChecked == true;
        FavoriteScopeOnly.IsEnabled = DeleteFavorites.IsChecked == true;
        RetentionValue.IsEnabled = !string.Equals(Selected(RetentionUnit), "永久", StringComparison.Ordinal);
        UpdateFrequency.IsEnabled = AutoCheckUpdates.IsChecked == true;
    }

    private void ShowSaveStatus(string message, bool isError = false)
    {
        SaveStatusText.Text = message;
        SaveStatusIcon.Glyph = isError ? "AlertTriangle" : "Check";
        SaveStatusIcon.IconBrush = FrozenBrush(isError ? Color.FromRgb(0xDC, 0x26, 0x26) : Color.FromRgb(0x16, 0xA3, 0x4A));
    }

    private bool TryBuildSettingsFromUi(out RuntimeSettings result, out string? error)
    {
        result = _settings;
        error = null;
        StorageValidationText.Visibility = Visibility.Collapsed;

        if (!TryInt(TextLimitMb, 0, 1024, "文本上限 MB", out var textLimitMb, out error)
            || !TryInt(ImageLimitMb, 0, 10240, "图片上限 MB", out var imageLimitMb, out error)
            || !TryInt(FileItemLimit, 1, 100, "文件卡片条数", out var fileItemLimit, out error)
            || !TryInt(RetentionValue, 0, 100000, "保留时长", out var retentionValue, out error)
            || !TryInt(MaxCount, 0, 10_000_000, "最大条数", out var maxCount, out error)
            || !TryInt(QuotaMb, 0, int.MaxValue, "最大空间 MB", out var quotaMb, out error)
            || !TryDouble(TriggerPercent, 10, 100, "配额触发阈值 %", out var trigger, out error)
            || !TryDouble(TargetPercent, 5, 100, "配额清理目标 %", out var target, out error)
            || !TryInt(QuotaCheckMinutes, 1, 1440, "配额巡检间隔", out var quotaCheckMinutes, out error)
            || !TryInt(CleanupIntervalHours, 1, 720, "过期清理间隔", out var cleanupIntervalHours, out error)
            || !TryInt(AutoUploadMb, 0, 102400, "自动上传阈值 MB", out var autoUploadMb, out error)
            || !TryInt(AutoDownloadMb, 0, 102400, "自动下载阈值 MB", out var autoDownloadMb, out error))
        {
            return false;
        }

        if (target >= trigger)
        {
            error = "清理目标百分比必须小于触发百分比。";
            StorageValidationText.Text = error;
            StorageValidationText.Visibility = Visibility.Visible;
            return false;
        }

        var manifest = EmptyToNull(ManifestUrl.Text);
        if (manifest is not null && (!Uri.TryCreate(manifest, UriKind.Absolute, out var manifestUri) || manifestUri.Scheme != Uri.UriSchemeHttps))
        {
            error = "更新清单必须是有效的 HTTPS 地址。";
            return false;
        }

        var enabledCardActions = _cardActionStates.Where(x => x.Enabled).Select(x => x.Name).Take(MaxActiveCardActions).ToArray();
        if (enabledCardActions.Length == 0) enabledCardActions = ["复制"];

        var current = _app.CurrentSettings;
        result = current with
        {
            RunAtStartup = Checked(RunAtStartup),
            RunAsAdmin = Checked(RunAsAdmin),
            ShowTrayIcon = Checked(ShowTrayIcon),
            ShowTaskbarIcon = Checked(ShowTaskbarIcon),
            WindowPosition = Selected(WindowPosition),
            FocusSearchOnOpen = Checked(FocusSearch),
            ClearSearchOnHide = Checked(ClearSearch),
            OpenShortcut = _openShortcutValue,
            SettingsShortcut = _settingsShortcutValue,
            TakeOverWinV = Checked(TakeOverWinV),
            CaptureText = Checked(CaptureText),
            CaptureHtml = Checked(CaptureHtml),
            CaptureRtf = Checked(CaptureRtf),
            CaptureImage = Checked(CaptureImage),
            CaptureFiles = Checked(CaptureFiles),
            CaptureOrder = _captureOrder.ToArray(),
            TextLimitMb = textLimitMb,
            ImageLimitMb = imageLimitMb,
            IgnorePasswordManagers = Checked(IgnorePasswordManagers),
            CollectSecrets = Checked(CollectSecrets),
            RedactSecrets = Checked(RedactSecrets),
            SyncSensitive = Checked(SyncSensitive),
            IgnoredApplications = _ignoredApps.ToArray(),
            ClickAction = Selected(ClickAction),
            MiddleClickAction = Selected(MiddleClick),
            CopyPlain = Checked(CopyPlain),
            CopyThenHideWindow = Checked(CopyThenHide),
            PastePlain = Checked(PastePlain),
            PasteFilesAsPath = Checked(PasteFilesAsPath),
            HoverPreview = Checked(HoverPreview),
            HoverPreviewDelayMs = int.TryParse(Selected(HoverDelay), out var hd) ? hd : 500,
            SpacePreview = Checked(SpacePreview),
            ShowOriginalPreview = Checked(OriginalPreview),
            AutoFavorite = Checked(AutoFavorite),
            UpdateOnReuse = Checked(UpdateOnReuse),
            AlwaysShowCardActions = Checked(AlwaysActions),
            CopySound = Checked(CopySound),
            CardActions = enabledCardActions,
            FileCardItemLimit = fileItemLimit,
            DefaultSort = Selected(DefaultSort),
            ConfirmDelete = Checked(ConfirmDelete),
            DeleteFavoriteItems = Checked(DeleteFavorites),
            DeleteFavoriteItemsOnlyInFavoriteGroup = Checked(FavoriteScopeOnly),
            DeletePinnedItems = Checked(DeletePinned),
            RetentionValue = retentionValue,
            RetentionUnit = Selected(RetentionUnit),
            MaxCount = maxCount,
            LocalQuotaBytes = quotaMb == 0 ? 0 : quotaMb * 1024L * 1024L,
            QuotaTriggerPercent = trigger,
            QuotaTargetPercent = target,
            QuotaCheckMinutes = quotaCheckMinutes,
            CleanupIntervalHours = cleanupIntervalHours,
            LanEnabled = Checked(LanEnabled),
            AutoWriteClipboard = Checked(AutoWriteClipboard),
            AutoUploadMb = autoUploadMb,
            AutoDownloadMb = autoDownloadMb,
            AutoCheckUpdates = Checked(AutoCheckUpdates),
            UpdateFrequency = Selected(UpdateFrequency),
            ReceivePrerelease = Checked(Prerelease),
            UpdateManifestUrl = manifest
        };
        return true;
    }

    private async Task CommitImmediateSettingsAsync()
    {
        if (_loading) return;
        UpdateDependentControlStates();
        if (!TryBuildSettingsFromUi(out var next, out var error))
        {
            ShowSaveStatus(error ?? "输入值无效", isError: true);
            return;
        }
        try
        {
            await _app.ApplySettingsAsync(next);
            _settings = next;
            ShowSaveStatus($"已保存 · {DateTime.Now:HH:mm:ss}");
            await RefreshSyncOverviewAsync();
        }
        catch (Exception ex)
        {
            ShowSaveStatus(ex.Message, isError: true);
        }
    }

    private async void InstantToggle_Changed(object sender, RoutedEventArgs e)
    {
        if (_loading) return;
        await CommitImmediateSettingsAsync();
    }

    private async void InstantCombo_Changed(object sender, SelectionChangedEventArgs e)
    {
        if (_loading || !IsLoaded) return;
        await CommitImmediateSettingsAsync();
    }

    private void DebouncedNumber_TextChanged(object sender, TextChangedEventArgs e)
    {
        if (_loading || !IsLoaded) return;
        _debounceTimer.Stop();
        _debounceTimer.Start();
    }

    private async void DebouncedNumber_LostFocus(object sender, RoutedEventArgs e)
    {
        if (_loading || !IsLoaded) return;
        if (_debounceTimer.IsEnabled)
        {
            _debounceTimer.Stop();
            await CommitImmediateSettingsAsync();
        }
    }

    private async void RunAsAdmin_Click(object sender, RoutedEventArgs e)
    {
        if (_loading) return;
        await CommitImmediateSettingsAsync();
        if (RunAsAdmin.IsChecked == true
            && !Win32Native.IsCurrentProcessElevated()
            && MessageBox.Show(this, "已开启管理员模式。是否现在以管理员权限重启 PurePaste？", "权限交接", MessageBoxButton.YesNo, MessageBoxImage.Information) == MessageBoxResult.Yes
            && UacHandoffService.RestartElevated())
        {
            _app.ExitApplication();
        }
    }

    private async void SyncSensitive_Click(object sender, RoutedEventArgs e)
    {
        if (_loading) return;
        _loading = true;
        SyncSensitiveOnSyncTab.IsChecked = SyncSensitive.IsChecked;
        _loading = false;
        await CommitImmediateSettingsAsync();
    }

    private async void SyncSensitiveOnSyncTab_Click(object sender, RoutedEventArgs e)
    {
        if (_loading) return;
        _loading = true;
        SyncSensitive.IsChecked = SyncSensitiveOnSyncTab.IsChecked;
        _loading = false;
        await CommitImmediateSettingsAsync();
    }

    // --- Hotkey Recorder ---

    private void OpenShortcutRecorder_Click(object sender, RoutedEventArgs e) => BeginShortcutRecording(OpenShortcutRecorder);
    private void SettingsShortcutRecorder_Click(object sender, RoutedEventArgs e) => BeginShortcutRecording(SettingsShortcutRecorder);

    private void BeginShortcutRecording(Button target)
    {
        CancelShortcutRecording();
        _recordingTarget = target;
        target.Content = "请按下组合键… (Esc 取消)";
        target.Focus();
    }

    private void CancelShortcutRecording()
    {
        if (_recordingTarget is null) return;
        OpenShortcutRecorder.Content = _openShortcutValue;
        SettingsShortcutRecorder.Content = _settingsShortcutValue;
        _recordingTarget = null;
    }

    private void ShortcutRecorder_LostFocus(object sender, KeyboardFocusChangedEventArgs e) => CancelShortcutRecording();

    private async void ShortcutRecorder_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (_recordingTarget is null || sender != _recordingTarget) return;
        e.Handled = true;

        var key = e.Key == Key.System ? e.SystemKey : e.Key;
        if (key == Key.Escape)
        {
            CancelShortcutRecording();
            return;
        }
        if (key is Key.LeftCtrl or Key.RightCtrl or Key.LeftAlt or Key.RightAlt
            or Key.LeftShift or Key.RightShift or Key.LWin or Key.RWin)
        {
            return;
        }

        var mods = Keyboard.Modifiers;
        var ctrl = mods.HasFlag(ModifierKeys.Control);
        var alt = mods.HasFlag(ModifierKeys.Alt);
        var shift = mods.HasFlag(ModifierKeys.Shift);
        var win = mods.HasFlag(ModifierKeys.Windows);
        if (!(ctrl || alt || shift || win))
        {
            ShortcutHint.Text = "请至少搭配 Ctrl、Alt、Shift 或 Win 修饰键之一。";
            return;
        }

        var vk = (uint)KeyInterop.VirtualKeyFromKey(key);
        var candidate = new ParsedShortcut(ctrl, alt, shift, win, vk).FormatCanonical();
        if (!ParsedShortcut.TryParse(candidate, out var parsed))
        {
            ShortcutHint.Text = "该按键暂不支持，请使用字母、数字、F1–F12、Space、Tab 或 Enter。";
            return;
        }
        var canonical = parsed.FormatCanonical();

        if (_recordingTarget == OpenShortcutRecorder && canonical == _settingsShortcutValue)
        {
            ShortcutHint.Text = "唤起剪贴板与打开设置不能使用同一个快捷键。";
            CancelShortcutRecording();
            return;
        }
        if (_recordingTarget == SettingsShortcutRecorder && canonical == _openShortcutValue)
        {
            ShortcutHint.Text = "唤起剪贴板与打开设置不能使用同一个快捷键。";
            CancelShortcutRecording();
            return;
        }

        if (_recordingTarget == OpenShortcutRecorder) _openShortcutValue = canonical;
        else _settingsShortcutValue = canonical;

        ShortcutHint.Text = "支持 Ctrl / Alt / Shift / Win 组合键；Alt 组合键会自动抑制目标窗口菜单栏焦点。";
        CancelShortcutRecording();
        await CommitImmediateSettingsAsync();
    }

    private async void ResetOpenShortcut_Click(object sender, RoutedEventArgs e)
    {
        CancelShortcutRecording();
        if (_settingsShortcutValue == "Alt+C") _settingsShortcutValue = "Alt+X";
        _openShortcutValue = "Alt+C";
        OpenShortcutRecorder.Content = _openShortcutValue;
        SettingsShortcutRecorder.Content = _settingsShortcutValue;
        await CommitImmediateSettingsAsync();
    }

    private async void ResetSettingsShortcut_Click(object sender, RoutedEventArgs e)
    {
        CancelShortcutRecording();
        if (_openShortcutValue == "Alt+X") _openShortcutValue = "Alt+C";
        _settingsShortcutValue = "Alt+X";
        OpenShortcutRecorder.Content = _openShortcutValue;
        SettingsShortcutRecorder.Content = _settingsShortcutValue;
        await CommitImmediateSettingsAsync();
    }

    // --- Capture Order Reorder ---

    private void BindCaptureOrder()
    {
        CaptureOrderList.ItemsSource = _captureOrder
            .Select((name, i) => new OrderItemModel(name, i + 1, i > 0, i < _captureOrder.Count - 1))
            .ToArray();
    }

    private async void CaptureOrderUp_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: string name }) return;
        var idx = _captureOrder.IndexOf(name);
        if (idx <= 0) return;
        (_captureOrder[idx - 1], _captureOrder[idx]) = (_captureOrder[idx], _captureOrder[idx - 1]);
        BindCaptureOrder();
        await CommitImmediateSettingsAsync();
    }

    private async void CaptureOrderDown_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: string name }) return;
        var idx = _captureOrder.IndexOf(name);
        if (idx < 0 || idx >= _captureOrder.Count - 1) return;
        (_captureOrder[idx + 1], _captureOrder[idx]) = (_captureOrder[idx], _captureOrder[idx + 1]);
        BindCaptureOrder();
        await CommitImmediateSettingsAsync();
    }

    // --- Ignored Apps List ---

    private void BindIgnoredApps()
    {
        IgnoredAppsList.ItemsSource = _ignoredApps.ToArray();
        IgnoredAppsEmptyText.Visibility = _ignoredApps.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    private async void AddIgnoredApp_Click(object sender, RoutedEventArgs e) => await AddIgnoredAppAsync(NewIgnoredAppBox.Text);

    private async void NewIgnoredAppBox_KeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Enter)
        {
            e.Handled = true;
            await AddIgnoredAppAsync(NewIgnoredAppBox.Text);
        }
    }

    private async void BrowseIgnoredApp_Click(object sender, RoutedEventArgs e)
    {
        var dialog = new OpenFileDialog
        {
            Title = "选择要忽略的应用程序",
            Filter = "可执行程序 (*.exe)|*.exe|所有文件 (*.*)|*.*",
            CheckFileExists = true
        };
        if (dialog.ShowDialog(this) == true)
            await AddIgnoredAppAsync(dialog.FileName);
    }

    private async Task AddIgnoredAppAsync(string raw)
    {
        var trimmed = raw.Trim();
        if (string.IsNullOrWhiteSpace(trimmed)) return;
        if (!_ignoredApps.Contains(trimmed, StringComparer.OrdinalIgnoreCase))
        {
            _ignoredApps.Add(trimmed);
            BindIgnoredApps();
            await CommitImmediateSettingsAsync();
        }
        NewIgnoredAppBox.Clear();
    }

    private async void RemoveIgnoredApp_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: string value }) return;
        _ignoredApps.RemoveAll(x => string.Equals(x, value, StringComparison.OrdinalIgnoreCase));
        BindIgnoredApps();
        await CommitImmediateSettingsAsync();
    }

    // --- Card Actions Checklist & Reorder (aligned to DockWindow 6-item limit) ---

    private void BindCardActions()
    {
        var enabledCount = _cardActionStates.Count(x => x.Enabled);
        CardActionsCountText.Text = $"已启用 {enabledCount} / {MaxActiveCardActions}";
        CardActionsList.ItemsSource = _cardActionStates
            .Select((item, i) => new CardActionItemModel(
                item.Name,
                item.Enabled,
                CanToggle: item.Enabled ? enabledCount > 1 : enabledCount < MaxActiveCardActions,
                CanMoveUp: i > 0,
                CanMoveDown: i < _cardActionStates.Count - 1))
            .ToArray();
    }

    private async void CardActionToggle_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not CheckBox { Tag: string name } box) return;
        var idx = _cardActionStates.FindIndex(x => x.Name == name);
        if (idx < 0) return;
        var wantEnabled = box.IsChecked == true;
        var currentEnabled = _cardActionStates.Count(x => x.Enabled);
        if (wantEnabled && currentEnabled >= MaxActiveCardActions)
        {
            BindCardActions();
            return;
        }
        if (!wantEnabled && currentEnabled <= 1)
        {
            BindCardActions();
            return;
        }
        _cardActionStates[idx] = (name, wantEnabled);
        BindCardActions();
        await CommitImmediateSettingsAsync();
    }

    private async void CardActionUp_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: string name }) return;
        var idx = _cardActionStates.FindIndex(x => x.Name == name);
        if (idx <= 0) return;
        (_cardActionStates[idx - 1], _cardActionStates[idx]) = (_cardActionStates[idx], _cardActionStates[idx - 1]);
        BindCardActions();
        await CommitImmediateSettingsAsync();
    }

    private async void CardActionDown_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: string name }) return;
        var idx = _cardActionStates.FindIndex(x => x.Name == name);
        if (idx < 0 || idx >= _cardActionStates.Count - 1) return;
        (_cardActionStates[idx + 1], _cardActionStates[idx]) = (_cardActionStates[idx], _cardActionStates[idx + 1]);
        BindCardActions();
        await CommitImmediateSettingsAsync();
    }

    private void ManageGroups_Click(object sender, RoutedEventArgs e) => ManagementWindows.ShowGroupManager(_app, this);

    // --- Onboarding & Reset ---

    private async void RestartOnboarding_Click(object sender, RoutedEventArgs e)
    {
        await _app.ShowOnboardingAsync(this);
        _settings = _app.CurrentSettings;
        LoadSettings(_settings);
    }

    private async void ResetSettings_Click(object sender, RoutedEventArgs e)
    {
        if (MessageBox.Show(
                this,
                "确定将所有偏好设置恢复为默认值吗？\n\n这不会删除剪贴板历史记录、已配对设备或同步空间密钥。",
                "恢复默认偏好设置",
                MessageBoxButton.YesNo,
                MessageBoxImage.Warning) != MessageBoxResult.Yes)
            return;

        var preservedHubUrl = _app.CurrentSettings.HubUrl;
        var preservedHubPin = _app.CurrentSettings.HubTlsSpkiPin;
        var preservedHubEnabled = _app.CurrentSettings.HubEnabled;
        var defaults = new RuntimeSettings
        {
            OnboardingCompleted = true,
            HubUrl = preservedHubUrl,
            HubTlsSpkiPin = preservedHubPin,
            HubEnabled = preservedHubEnabled
        };
        await _app.ApplySettingsAsync(defaults);
        _settings = defaults;
        LoadSettings(defaults);
        ShowSaveStatus("已恢复默认设置");
    }

    // --- Storage ---

    private async void RefreshStorage_Click(object sender, RoutedEventArgs e) => await RefreshStorageAsync();

    private async void CleanCaches_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            var count = await _store.CleanLocalCachesAsync();
            BitmapMemoryCache.Invalidate();
            await RefreshStorageAsync();
            MessageBox.Show(this, $"已清理 {count} 个缩略图或应用图标缓存文件。", "清理完成", MessageBoxButton.OK, MessageBoxImage.Information);
        }
        catch (Exception ex) { Error(ex.Message); }
    }

    private void OpenData_Click(object sender, RoutedEventArgs e) => OpenDirectory(_app.DataRoot);
    private void OpenLogs_Click(object sender, RoutedEventArgs e) => OpenDirectory(Path.Combine(_app.DataRoot, "logs"));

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

    // --- Sync Hero Card, LAN & Hub ---

    private async Task RefreshSyncOverviewAsync()
    {
        try
        {
            var state = await _app.GetSyncStateAsync();
            var peers = await _store.GetPeersAsync();
            var activePaired = peers.Count(p => !p.IsRevoked);
            var onlineLan = _app.OnlinePeerCount;
            var port = _app.LocalPort;

            var spaceTitle = string.IsNullOrWhiteSpace(state.SpaceName) ? "我的同步空间" : state.SpaceName;
            HeroSpaceName.Text = spaceTitle;
            if (!SpaceNameBox.IsKeyboardFocusWithin) SpaceNameBox.Text = spaceTitle;
            HeroEpochBadge.Text = $"Epoch #{state.KeyEpoch}";
            HeroLanPortText.Text = _app.CurrentSettings.LanEnabled && port > 0 ? $"LAN :{port}" : "LAN 未监听";
            HeroSpaceIdBox.Text = state.SpaceId;
            RotateKeyBtn.Content = $"轮换空间密钥 (Epoch #{state.KeyEpoch})";

            PairedPeersSummary.Text = $"已配对 {activePaired} 台设备 · 当前在线 {onlineLan} 台";

            // 局域网实时状态徽章
            if (!_app.CurrentSettings.LanEnabled)
            {
                StylePill(LanStatusPill, LanStatusPillText, "局域网 已关闭", Color.FromArgb(0x20, 0x80, 0x80, 0x80), Color.FromRgb(0x6B, 0x72, 0x80));
            }
            else if (onlineLan > 0)
            {
                StylePill(LanStatusPill, LanStatusPillText, $"● 局域网 {onlineLan} 台在线", Color.FromArgb(0x22, 0x16, 0xA3, 0x4A), Color.FromRgb(0x16, 0xA3, 0x4A));
            }
            else
            {
                StylePill(LanStatusPill, LanStatusPillText, "○ 局域网 0 台在线", Color.FromArgb(0x20, 0x02, 0x84, 0xC7), Color.FromRgb(0x02, 0x84, 0xC7));
            }

            // Go Hub 实时状态徽章
            if (!_app.CurrentSettings.HubEnabled || string.IsNullOrWhiteSpace(_app.CurrentSettings.HubUrl))
            {
                StylePill(HubStatusPill, HubStatusPillText, "○ Go Hub 未配置", Color.FromArgb(0x20, 0x80, 0x80, 0x80), Color.FromRgb(0x6B, 0x72, 0x80));
            }
            else if (_app.IsHubConnected)
            {
                StylePill(HubStatusPill, HubStatusPillText, "● Go Hub 已连接", Color.FromArgb(0x22, 0x16, 0xA3, 0x4A), Color.FromRgb(0x16, 0xA3, 0x4A));
            }
            else
            {
                StylePill(HubStatusPill, HubStatusPillText, "◐ Go Hub 连接中 / 待验证", Color.FromArgb(0x22, 0xD9, 0x77, 0x06), Color.FromRgb(0xD9, 0x77, 0x06));
            }
        }
        catch { }
    }

    private async void CopySpaceId_Click(object sender, RoutedEventArgs e)
    {
        if (string.IsNullOrWhiteSpace(HeroSpaceIdBox.Text)) return;
        try
        {
            await _app.CopyTextWithOriginAsync(HeroSpaceIdBox.Text, "space-id-copy");
            CopySpaceIdBtn.Content = "✓ 已复制";
            await Task.Delay(1500);
            CopySpaceIdBtn.Content = "复制";
        }
        catch (Exception ex) { Error(ex.Message); }
    }

    private async void SaveSpaceName_Click(object sender, RoutedEventArgs e)
    {
        SaveSpaceNameBtn.IsEnabled = false;
        try
        {
            var saved = await _app.UpdateSpaceNameAsync(SpaceNameBox.Text);
            SpaceNameBox.Text = saved;
            HeroSpaceName.Text = saved;
            ShowInlineFeedback(SpaceNameFeedback, $"✓ 同步空间名称已更新为“{saved}”", isError: false);
        }
        catch (Exception ex)
        {
            ShowInlineFeedback(SpaceNameFeedback, ex.Message, isError: true);
        }
        finally
        {
            SaveSpaceNameBtn.IsEnabled = true;
        }
    }

    private async void SaveDeviceName_Click(object sender, RoutedEventArgs e)
    {
        SaveDeviceNameBtn.IsEnabled = false;
        try
        {
            await _app.UpdateDeviceNameAsync(DeviceNameBox.Text);
            DeviceNameBox.Text = _app.Identity.DeviceName;
            ShowInlineFeedback(DeviceNameFeedback, $"✓ 设备名称已更新为“{_app.Identity.DeviceName}”", isError: false);
            await RefreshSyncOverviewAsync();
        }
        catch (Exception ex)
        {
            ShowInlineFeedback(DeviceNameFeedback, ex.Message, isError: true);
        }
        finally
        {
            SaveDeviceNameBtn.IsEnabled = true;
        }
    }

    private async void ForceReconnect_Click(object sender, RoutedEventArgs e)
    {
        _app.ForceReconnect();
        ShowSaveStatus("已触发局域网与 Hub 重连");
        await RefreshSyncOverviewAsync();
    }

    private async void OpenPairingDialog_Click(object sender, RoutedEventArgs e)
    {
        var paired = DialogSupport.ShowPairingDialog(_app, _store, this);
        if (paired)
        {
            _settings = _app.CurrentSettings;
            LoadSettings(_settings);
            HubToken.Text = await _app.ReadCurrentHubTokenAsync();
        }
        await RefreshSyncOverviewAsync();
    }

    private void PeerManager_Click(object sender, RoutedEventArgs e) => _app.ShowLanStatus(this);
    private void TransferCenter_Click(object sender, RoutedEventArgs e) => ManagementWindows.ShowTransferCenter(_app, this);

    private async void HubEnabled_Click(object sender, RoutedEventArgs e)
    {
        if (_loading) return;
        var wantEnabled = HubEnabled.IsChecked == true;
        if (!wantEnabled)
        {
            var next = _app.CurrentSettings with { HubEnabled = false };
            await _app.ApplySettingsAsync(next);
            _settings = next;
            ShowInlineFeedback(HubFeedbackText, "已暂停 Go Hub 中转（局域网直连不受影响）。", isError: false);
            await RefreshSyncOverviewAsync();
            return;
        }

        // 若已填好地址与 Token，打开开关直接尝试连接；否则提示点击「保存并连接」
        var url = EmptyToNull(HubUrl.Text);
        var token = HubToken.Text.Trim();
        if (url is not null && token.Length > 0 && Uri.TryCreate(url, UriKind.Absolute, out var uri) && uri.Scheme == Uri.UriSchemeHttps)
        {
            await SaveAndConnectHubAsync();
        }
        else
        {
            ShowInlineFeedback(HubFeedbackText, "请填写 Hub HTTPS 地址与 hub_token 后点击「保存并连接」。", isError: false);
        }
    }

    private async void CopyHubToken_Click(object sender, RoutedEventArgs e)
    {
        var token = HubToken.Text.Trim();
        if (string.IsNullOrEmpty(token))
        {
            ShowInlineFeedback(HubFeedbackText, "当前尚未填写 hub_token。", isError: true);
            return;
        }
        try
        {
            await _app.CopyHubTokenAsync(token);
            CopyHubTokenBtn.Content = "✓ 已复制";
            await Task.Delay(1500);
            CopyHubTokenBtn.Content = "复制";
        }
        catch (Exception ex) { Error(ex.Message); }
    }

    private async void SaveHub_Click(object sender, RoutedEventArgs e) => await SaveAndConnectHubAsync();

    private async Task SaveAndConnectHubAsync()
    {
        SaveHubBtn.IsEnabled = false;
        try
        {
            var url = EmptyToNull(HubUrl.Text) ?? throw new InvalidDataException("请填写 Hub HTTPS 地址。");
            if (!Uri.TryCreate(url, UriKind.Absolute, out var uri) || uri.Scheme != Uri.UriSchemeHttps)
                throw new InvalidDataException("Hub 地址必须使用 HTTPS 协议。");

            var cleanToken = HubToken.Text.Trim();
            if (string.IsNullOrWhiteSpace(cleanToken))
                throw new InvalidDataException("请填写访问凭证 hub_token。");

            var pin = EmptyToNull(HubTlsSpkiPin.Text);
            if (pin is not null && !DeviceCertificateStore.IsCanonicalPin(pin, out _))
                throw new InvalidDataException("Hub 证书指纹格式无效（需 32 字节 Base64URL SPKI 指纹）。");

            // 仅正交重建 Hub 连接，绝不中断局域网服务，且永不清空 HubToken.Text！
            await _app.ConfigureHubAsync(uri, cleanToken, pin);
            _loading = true;
            HubEnabled.IsChecked = true;
            _loading = false;
            _settings = _app.CurrentSettings;

            var health = await _app.ValidateHubHealthAsync();
            var verText = string.IsNullOrWhiteSpace(health.ServerVersion) ? $"协议 v{health.ProtocolVersion}" : $"服务端 v{health.ServerVersion}";
            ShowInlineFeedback(HubFeedbackText, $"✓ 已保存并连接云端同步（{verText}，局域网直连未中断）。", isError: false);
            await RefreshSyncOverviewAsync();
        }
        catch (Exception ex)
        {
            ShowInlineFeedback(HubFeedbackText, "连接失败：" + ex.Message, isError: true);
        }
        finally
        {
            SaveHubBtn.IsEnabled = true;
        }
    }

    private async void TestHub_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            var cleanToken = HubToken.Text.Trim();
            if (cleanToken.Length > 0 && Uri.TryCreate(HubUrl.Text.Trim(), UriKind.Absolute, out var uri))
                await _app.ConfigureHubAsync(uri, cleanToken, EmptyToNull(HubTlsSpkiPin.Text));
            var health = await _app.ValidateHubHealthAsync();
            var verText = string.IsNullOrWhiteSpace(health.ServerVersion) ? $"协议 v{health.ProtocolVersion}" : $"服务端 v{health.ServerVersion}";
            ShowInlineFeedback(HubFeedbackText, $"✓ 云端连接正常（{verText}）。", isError: false);
            await RefreshSyncOverviewAsync();
        }
        catch (Exception ex)
        {
            ShowInlineFeedback(HubFeedbackText, "测试失败：" + ex.Message, isError: true);
        }
    }

    private void CloudManager_Click(object sender, RoutedEventArgs e) => _app.ShowCloudStatus(this);

    private async void DisconnectHub_Click(object sender, RoutedEventArgs e)
    {
        if (MessageBox.Show(
                this,
                "确定断开自建 Go Hub 吗？\n\n断开后将清除本机保存的 Hub 地址与访问凭证，但不会删除本机或云端已有历史，局域网直连不受影响。",
                "断开 Go Hub",
                MessageBoxButton.YesNo,
                MessageBoxImage.Warning) != MessageBoxResult.Yes)
            return;

        try
        {
            await _app.DisableHubAsync();
            _loading = true;
            HubEnabled.IsChecked = false;
            HubUrl.Text = string.Empty;
            HubTlsSpkiPin.Text = string.Empty;
            HubToken.Text = string.Empty;
            _loading = false;
            _settings = _app.CurrentSettings;
            ShowInlineFeedback(HubFeedbackText, "已断开 Go Hub 连接（局域网直连未中断）。", isError: false);
            await RefreshSyncOverviewAsync();
        }
        catch (Exception ex) { Error(ex.Message); }
    }

    private async void RotateKey_Click(object sender, RoutedEventArgs e)
    {
        if (MessageBox.Show(
                this,
                "将通过 POST /lan/v3/key-rotate 向所有已配对局域网设备分发新密钥，并在已配置 Hub 时执行 Epoch Cutover 清空旧纪元密文，随后原子切换本机密钥纪元。继续吗？",
                "轮换空间密钥",
                MessageBoxButton.YesNo,
                MessageBoxImage.Warning) != MessageBoxResult.Yes)
            return;
        try
        {
            var epoch = await _app.RotateKeysAsync(EmptyToNull(HubToken.Text));
            HubToken.Text = await _app.ReadCurrentHubTokenAsync();
            var handoff = await RefreshHubTokenHandoffAsync();
            await RefreshSyncOverviewAsync();
            MessageBox.Show(
                this,
                $"密钥轮换完成，当前纪元：Epoch #{epoch}。" + (handoff is null ? string.Empty : "\n\n新 Hub Token 已受 DPAPI 保护并显示为待交接，请复制后更新 Hub 配置。"),
                "轮换完成", MessageBoxButton.OK, MessageBoxImage.Information);
        }
        catch (Exception ex) { Error(ex.Message); }
    }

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

    private async void LeaveSpace_Click(object sender, RoutedEventArgs e)
    {
        if (MessageBox.Show(
                this,
                "确定离开当前同步空间吗？\n\n• 本机所有剪贴板历史将 100% 保留；\n• 将清除旧空间的密钥、已配对设备与 Hub 配置，并为本机创建一个全新的独立本地空间（Epoch #1）。",
                "离开当前同步空间",
                MessageBoxButton.YesNo,
                MessageBoxImage.Warning) != MessageBoxResult.Yes)
            return;

        try
        {
            await _app.LeaveSpaceAsync();
            _settings = _app.CurrentSettings;
            LoadSettings(_settings);
            HubToken.Text = await _app.ReadCurrentHubTokenAsync();
            await RefreshHubTokenHandoffAsync();
            await RefreshSyncOverviewAsync();
            MessageBox.Show(this, "已离开原同步空间，并已在本机创建全新独立本地空间。", "已离开空间", MessageBoxButton.OK, MessageBoxImage.Information);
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

    private async Task<HubTokenHandoff?> RefreshHubTokenHandoffAsync()
    {
        var handoff = await _app.ReadHubTokenHandoffAsync();
        HubTokenHandoffPanel.Visibility = handoff is null ? Visibility.Collapsed : Visibility.Visible;
        if (handoff is not null)
            HubTokenHandoffStatus.Text = $"第 {handoff.KeyEpoch} 轮的新 Token 仍待写入 Hub 配置。关闭应用或重启后此状态仍会保留。";
        return handoff;
    }

    // --- Update & About ---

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
                ?? throw new InvalidDataException("请先在下方「高级更新源」中填写 Windows v3 更新清单 HTTPS 地址。");
            _availableUpdate = await _app.UpdateClient.CheckAsync(new Uri(manifest), Checked(Prerelease));
            if (_availableUpdate is null)
            {
                UpdateStatus.Text = "当前已是最新版本。";
            }
            else
            {
                CheckUpdateBtn.Content = $"下载并安装 v{_availableUpdate.VersionText}";
                UpdateStatus.Text = $"发现版本 {_availableUpdate.VersionText}\n{_availableUpdate.Notes}\n点击按钮将下载、校验 SHA-256 并自动启动安装。";
            }
        }
        catch (Exception ex) { Error(ex.Message); }
    }

    private void OpenGitHub_Click(object sender, RoutedEventArgs e) =>
        Process.Start(new ProcessStartInfo("https://github.com/git-blame-cat/PurePaste") { UseShellExecute = true });

    // --- Helpers ---

    private static void StylePill(Border pill, TextBlock label, string text, Color bg, Color fg)
    {
        pill.Background = FrozenBrush(bg);
        label.Text = text;
        label.Foreground = FrozenBrush(fg);
    }

    private static void ShowInlineFeedback(TextBlock target, string text, bool isError)
    {
        target.Text = text;
        target.Foreground = FrozenBrush(isError ? Color.FromRgb(0xDC, 0x26, 0x26) : Color.FromRgb(0x16, 0xA3, 0x4A));
        target.Visibility = Visibility.Visible;
    }

    private static Brush FrozenBrush(Color c)
    {
        var b = new SolidColorBrush(c);
        b.Freeze();
        return b;
    }

    private static bool Checked(CheckBox box) => box.IsChecked == true;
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

    private static bool TryInt(TextBox box, int min, int max, string label, out int value, out string? error)
    {
        if (int.TryParse(box.Text.Trim(), out value) && value >= min && value <= max)
        {
            error = null;
            return true;
        }
        error = $"{label}需为 {min}–{max} 之间的整数。";
        return false;
    }

    private static bool TryDouble(TextBox box, double min, double max, string label, out double value, out string? error)
    {
        if (double.TryParse(box.Text.Trim(), out value) && value >= min && value <= max)
        {
            error = null;
            return true;
        }
        error = $"{label}需为 {min}–{max} 之间的数值。";
        return false;
    }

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

    public sealed record OrderItemModel(string Name, int Rank, bool CanMoveUp, bool CanMoveDown);
    public sealed record CardActionItemModel(string Name, bool IsEnabled, bool CanToggle, bool CanMoveUp, bool CanMoveDown);
}
