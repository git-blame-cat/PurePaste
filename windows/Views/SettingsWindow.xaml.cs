using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Shapes;
using System.Windows.Threading;
using Microsoft.Win32;
using PurePaste.Platform;
using PurePaste.Storage;
using PurePaste.Sync;
using PurePaste.Update;
using Brush = System.Windows.Media.Brush;
using Color = System.Windows.Media.Color;
using Path = System.IO.Path;

namespace PurePaste.Views;

public partial class SettingsWindow : Window
{
    private static readonly string[] AllCaptureOrderItems = ["文件", "图片", "HTML", "RTF", "纯文本"];
    private static readonly string[] PageTitles =
    [
        "通用与快捷键", "采集与隐私", "内容与交互", "窗口与存储", "多端同步", "更新与关于"
    ];

    private readonly App _app;
    private readonly WindowsUiStore _store;
    private readonly DispatcherTimer _debounceTimer;
    private RuntimeSettings _settings;
    private bool _loading;
    private string _openShortcutValue = "Alt+C";
    private string _settingsShortcutValue = "Alt+X";
    private Button? _recordingTarget;
    private List<string> _captureOrder = [];
    private List<string> _ignoredApps = [];
    private IReadOnlyList<SourceApplicationRow> _recentSources = [];

    public SettingsWindow(App app, WindowsUiStore store, RuntimeSettings settings, int initialPage = 0)
    {
        _app = app;
        _store = store;
        _settings = settings;
        InitializeComponent();

        _debounceTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(450) };
        _debounceTimer.Tick += async (_, _) =>
        {
            _debounceTimer.Stop();
            await CommitImmediateSettingsAsync();
        };

        ApplySettingsTheme();
        LoadSettings(settings);

        SourceInitialized += (_, _) => ApplyWindowTitleBarTheme();
        SystemEvents.UserPreferenceChanged += OnUserPreferenceChanged;
        _app.SyncStatusUpdated += OnAppSyncStatusUpdated;
        _app.SettingsChanged += OnAppSettingsChanged;
        _app.UpdateStateChanged += OnAppUpdateStateChanged;
        Closing += OnWindowClosing;
        Closed += (_, _) =>
        {
            _debounceTimer.Stop();
            SystemEvents.UserPreferenceChanged -= OnUserPreferenceChanged;
            _app.SyncStatusUpdated -= OnAppSyncStatusUpdated;
            _app.SettingsChanged -= OnAppSettingsChanged;
            _app.UpdateStateChanged -= OnAppUpdateStateChanged;
        };

        Loaded += async (_, _) =>
        {
            SelectPage(initialPage);
            RefreshUpdateUi();
            HubToken.Text = await _app.ReadCurrentHubTokenAsync();
            await RefreshGroupsMetaAsync();
            await RefreshRecentSourceAppsAsync();
            await RefreshSyncOverviewAsync();
            await RefreshHubTokenHandoffAsync();
            await RefreshStorageAsync();
        };
    }

    public void SelectPage(int index)
    {
        NavRail.SelectedIndex = Math.Clamp(index, 0, PageTitles.Length - 1);
    }

    private void OnUserPreferenceChanged(object? sender, UserPreferenceChangedEventArgs e)
    {
        if (e.Category is UserPreferenceCategory.General or UserPreferenceCategory.Color or UserPreferenceCategory.VisualStyle)
            Dispatcher.BeginInvoke(() =>
            {
                ApplySettingsTheme();
                ApplyWindowTitleBarTheme();
                _ = RefreshSyncOverviewAsync();
            });
    }

    private void ApplyWindowTitleBarTheme()
    {
        var hwnd = new WindowInteropHelper(this).Handle;
        if (hwnd == IntPtr.Zero) return;
        var darkValue = WindowMaterialService.IsDarkMode() ? 1 : 0;
        _ = Win32Native.DwmSetWindowAttribute(hwnd, Win32Native.DWMWA_USE_IMMERSIVE_DARK_MODE, ref darkValue, sizeof(int));
    }

    private void ApplySettingsTheme()
    {
        var dark = WindowMaterialService.IsDarkMode();
        Resources["MacSidebarBg"] = UiHelpers.FrozenBrush(dark ? Color.FromRgb(0x1D, 0x1E, 0x22) : Color.FromRgb(0xEF, 0xF0, 0xF4));
        Resources["MacDetailBg"] = UiHelpers.FrozenBrush(dark ? Color.FromRgb(0x17, 0x18, 0x1B) : Color.FromRgb(0xF5, 0xF5, 0xF7));
        Resources["MacCardBg"] = UiHelpers.FrozenBrush(dark ? Color.FromRgb(0x23, 0x24, 0x28) : Color.FromRgb(0xFF, 0xFF, 0xFF));
        Resources["MacCardBorder"] = UiHelpers.FrozenBrush(dark ? Color.FromArgb(0x18, 0xFF, 0xFF, 0xFF) : Color.FromArgb(0x14, 0x00, 0x00, 0x00));
        Resources["MacDividerBrush"] = UiHelpers.FrozenBrush(dark ? Color.FromArgb(0x14, 0xFF, 0xFF, 0xFF) : Color.FromArgb(0x10, 0x00, 0x00, 0x00));
        Resources["MacPrimaryText"] = UiHelpers.FrozenBrush(dark ? Color.FromRgb(0xF5, 0xF5, 0xF7) : Color.FromRgb(0x1D, 0x1D, 0x1F));
        Resources["MacSecondaryText"] = UiHelpers.FrozenBrush(dark ? Color.FromRgb(0x98, 0x98, 0x9D) : Color.FromRgb(0x6E, 0x6E, 0x73));
        Resources["MacNavHoverBg"] = UiHelpers.FrozenBrush(dark ? Color.FromArgb(0x14, 0xFF, 0xFF, 0xFF) : Color.FromArgb(0x0E, 0x00, 0x00, 0x00));
        Resources["MacControlBg"] = UiHelpers.FrozenBrush(dark ? Color.FromRgb(0x2C, 0x2D, 0x32) : Color.FromRgb(0xFF, 0xFF, 0xFF));
        Resources["MacControlHoverBg"] = UiHelpers.FrozenBrush(dark ? Color.FromRgb(0x36, 0x37, 0x3D) : Color.FromRgb(0xF3, 0xF4, 0xF6));
        Resources["MacControlBorder"] = UiHelpers.FrozenBrush(dark ? Color.FromArgb(0x28, 0xFF, 0xFF, 0xFF) : Color.FromArgb(0x22, 0x00, 0x00, 0x00));
        Resources["MacSwitchOffBg"] = UiHelpers.FrozenBrush(dark ? Color.FromRgb(0x47, 0x48, 0x4E) : Color.FromRgb(0xD1, 0xD5, 0xDB));
        Resources["MacChipBg"] = UiHelpers.FrozenBrush(dark ? Color.FromArgb(0x1A, 0xFF, 0xFF, 0xFF) : Color.FromArgb(0x0F, 0x00, 0x00, 0x00));
        Background = (Brush)Resources["MacDetailBg"];
        Foreground = (Brush)Resources["MacPrimaryText"];
    }

    private void OnAppUpdateStateChanged()
    {
        if (!IsVisible) return;
        _ = Dispatcher.InvokeAsync(RefreshUpdateUi);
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
                SyncEnabled.IsChecked = updated.SyncEnabled;
                LanEnabled.IsChecked = updated.LanEnabled;
                HubEnabled.IsChecked = updated.HubEnabled;
                HubUrl.Text = updated.HubUrl ?? string.Empty;
                HubTlsSpkiPin.Text = updated.HubTlsSpkiPin ?? string.Empty;
                UpdateDependentControlStates();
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
        PageHeaderTitle.Text = PageTitles[idx];
        SyncToolbarActions.Visibility = idx == 4 ? Visibility.Visible : Visibility.Collapsed;
        ContentScroller.ScrollToHome();
        if (idx == 1) _ = RefreshRecentSourceAppsAsync();
        if (idx == 2 || idx == 3) _ = RefreshGroupsMetaAsync();
        if (idx == 3) _ = RefreshStorageAsync();
        if (idx == 4) _ = RefreshSyncOverviewAsync();
    }

    private void LoadSettings(RuntimeSettings value)
    {
        _loading = true;
        try
        {
            var ver = Assembly.GetEntryAssembly()?.GetName().Version?.ToString(3) ?? "3.0.22";
            SidebarVersionText.Text = $"v{ver}";
            VersionText.Text = $"v{ver} · Windows x64";
            DataDirPathText.Text = _app.DataRoot;

            RunAtStartup.IsChecked = value.RunAtStartup;
            RunAsAdmin.IsChecked = value.RunAsAdmin;
            ShowTrayIcon.IsChecked = value.ShowTrayIcon;
            ShowTaskbarIcon.IsChecked = value.ShowTaskbarIcon;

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

            _ignoredApps = value.IgnoredApplications
                .Where(x => !string.IsNullOrWhiteSpace(x))
                .Select(x => x.Trim())
                .Distinct(StringComparer.OrdinalIgnoreCase)
                .ToList();
            BindIgnoredApps();

            SelectByContent(ClickAction, value.ClickAction);
            SelectByContent(MiddleClick, value.MiddleClickAction);
            CopyPlain.IsChecked = value.CopyPlain;
            CopyThenHide.IsChecked = value.CopyThenHideWindow;
            PastePlain.IsChecked = value.PastePlain;
            PasteFilesAsPath.IsChecked = value.PasteFilesAsPath;
            AutoFavorite.IsChecked = value.AutoFavorite;
            UpdateOnReuse.IsChecked = value.UpdateOnReuse;
            CopySound.IsChecked = value.CopySound;

            HoverPreview.IsChecked = value.HoverPreview;
            SelectByTagOrContent(HoverDelay, value.HoverPreviewDelayMs.ToString());
            SpacePreview.IsChecked = value.SpacePreview;
            OriginalPreview.IsChecked = value.ShowOriginalPreview;
            AlwaysActions.IsChecked = value.AlwaysShowCardActions;
            FileItemLimit.Text = value.FileCardItemLimit.ToString();

            ConfirmDelete.IsChecked = value.ConfirmDelete;
            DeleteFavorites.IsChecked = value.DeleteFavoriteItems;
            DeleteFavoriteConfirm.IsChecked = value.DeleteFavoriteConfirm;
            FavoriteScopeOnly.IsChecked = value.DeleteFavoriteItemsOnlyInFavoriteGroup;
            DeletePinned.IsChecked = value.DeletePinnedItems;
            DeletePinnedConfirm.IsChecked = value.DeletePinnedConfirm;

            SelectByContent(WindowPosition, value.WindowPosition);
            ScrollToTopOnOpen.IsChecked = value.ScrollToTopOnOpen;
            FocusSearch.IsChecked = value.FocusSearchOnOpen;
            ClearSearch.IsChecked = value.ClearSearchOnHide;
            SelectByContent(DefaultSort, value.DefaultSort);
            SelectByTagOrContent(SelectRangeOnOpen, value.SelectRangeOnOpen);
            SelectByTagOrContent(SelectCategoryOnOpen, value.SelectCategoryOnOpen);

            DockGlassBlurSlider.Value = Math.Clamp(value.DockGlassBlurRadius, 0, 40);
            DockGlassTintSlider.Value = Math.Clamp(value.DockGlassTintOpacity, 0, 90);
            PreviewGlassBlurSlider.Value = Math.Clamp(value.PreviewGlassBlurRadius, 0, 40);
            PreviewGlassTintSlider.Value = Math.Clamp(value.PreviewGlassTintOpacity, 0, 90);
            UpdateGlassValueTexts();

            RetentionValue.Text = value.RetentionValue.ToString();
            SelectByContent(RetentionUnit, value.RetentionUnit);
            MaxCount.Text = value.MaxCount.ToString();
            QuotaMb.Text = (value.LocalQuotaBytes / 1024L / 1024L).ToString();
            TriggerPercent.Text = value.QuotaTriggerPercent.ToString("0.##");
            TargetPercent.Text = value.QuotaTargetPercent.ToString("0.##");

            DeviceNameBox.Text = _app.Identity.DeviceName;
            SyncEnabled.IsChecked = value.SyncEnabled;
            LanEnabled.IsChecked = value.LanEnabled;
            HubEnabled.IsChecked = value.HubEnabled;
            AutoWriteClipboard.IsChecked = value.AutoWriteClipboard;
            SyncSensitive.IsChecked = value.SyncSensitive;
            AutoUploadMb.Text = value.AutoUploadMb.ToString();
            AutoDownloadMb.Text = value.AutoDownloadMb.ToString();
            HubUrl.Text = value.HubUrl ?? string.Empty;
            HubTlsSpkiPin.Text = value.HubTlsSpkiPin ?? string.Empty;

            AutoCheckUpdates.IsChecked = value.AutoCheckUpdates;
            AutoDownloadUpdates.IsChecked = value.AutoDownloadUpdates;
            SelectByTagOrContent(UpdateFrequency, value.UpdateFrequency);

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

        var favDeletable = DeleteFavorites.IsChecked == true;
        DeleteFavoriteConfirm.IsEnabled = favDeletable;
        FavoriteScopeOnly.IsEnabled = favDeletable;
        DeletePinnedConfirm.IsEnabled = DeletePinned.IsChecked == true;

        var rangeFav = string.Equals(SelectedTagOrContent(SelectRangeOnOpen), "favorite", StringComparison.Ordinal);
        SelectCategoryOnOpen.IsEnabled = !rangeFav;
        SelectGroupOnOpen.IsEnabled = !rangeFav;

        var unit = SelectedContent(RetentionUnit);
        var isForever = string.Equals(unit, "永久", StringComparison.Ordinal);
        RetentionValueRow.Visibility = isForever ? Visibility.Collapsed : Visibility.Visible;
        RetentionUnitSuffix.Text = unit;

        var hasQuota = int.TryParse(QuotaMb.Text.Trim(), out var quotaMb) && quotaMb > 0;
        TriggerPercent.IsEnabled = hasQuota;
        TargetPercent.IsEnabled = hasQuota;

        var syncOn = SyncEnabled.IsChecked == true;
        var lanOn = syncOn && LanEnabled.IsChecked == true;
        LanEnabled.IsEnabled = syncOn;
        AutoWriteClipboard.IsEnabled = syncOn;
        SyncSensitive.IsEnabled = syncOn;
        ShowQrPairBtn.IsEnabled = lanOn;
        JoinPairBtn.IsEnabled = lanOn;
        ToolbarScanNearbyBtn.IsEnabled = lanOn;
        ToolbarReconnectBtn.IsEnabled = syncOn;

        HubEnabled.IsEnabled = syncOn;
        HubConfigPanel.Visibility = HubEnabled.IsChecked == true ? Visibility.Visible : Visibility.Collapsed;
        AutoUploadMb.IsEnabled = syncOn;
        AutoDownloadMb.IsEnabled = syncOn;
        var hasHubUrl = !string.IsNullOrWhiteSpace(HubUrl.Text);
        ViewCloudBtn.IsEnabled = syncOn && HubEnabled.IsChecked == true && hasHubUrl;
        ResetCloudSpaceBtn.IsEnabled = hasHubUrl;

        SyncSensitiveSubtitle.Text = CollectSecrets.IsChecked == true
            ? "默认按本机配置控制敏感文本是否跨端同步；开启后不追溯历史敏感条目"
            : "当前已在「采集与隐私」中关闭收录敏感内容，仅在手动标记或开启收录后生效";

        UpdateFrequency.IsEnabled = AutoCheckUpdates.IsChecked == true;
        AutoDownloadUpdates.IsEnabled = AutoCheckUpdates.IsChecked == true;
    }

    private void ShowSaveStatus(string message, bool isError = false)
    {
        SaveStatusText.Text = message;
        SaveStatusText.Foreground = isError
            ? UiHelpers.FrozenBrush(Color.FromRgb(0xFF, 0x3B, 0x30))
            : (Brush)Resources["MacSecondaryText"];
    }

    private bool TryBuildSettingsFromUi(out RuntimeSettings result, out string? error)
    {
        result = _settings;
        error = null;
        StorageValidationText.Visibility = Visibility.Collapsed;

        var unit = SelectedContent(RetentionUnit);
        if (!string.Equals(unit, "永久", StringComparison.Ordinal)
            && (!int.TryParse(RetentionValue.Text.Trim(), out var rvCheck) || rvCheck <= 0))
        {
            var suggested = unit switch { "小时" => 24, "天" => 30, "周" => 4, "月" => 3, _ => 30 };
            RetentionValue.Text = suggested.ToString();
        }

        if (!TryInt(TextLimitMb, 0, 1024, "文本最大收录体积", out var textLimitMb, out error)
            || !TryInt(ImageLimitMb, 0, 10240, "图片最大收录体积", out var imageLimitMb, out error)
            || !TryInt(FileItemLimit, 1, 100, "文件卡片条数", out var fileItemLimit, out error)
            || !TryInt(RetentionValue, 0, 100000, "保留时长", out var retentionValue, out error)
            || !TryInt(MaxCount, 0, 10_000_000, "历史最大条数", out var maxCount, out error)
            || !TryInt(QuotaMb, 0, int.MaxValue, "最大本地存储", out var quotaMb, out error)
            || !TryDouble(TriggerPercent, 10, 100, "触发自动清理水位", out var trigger, out error)
            || !TryDouble(TargetPercent, 5, 100, "自动清理目标水位", out var target, out error)
            || !TryInt(AutoUploadMb, 0, 102400, "自动上传阈值", out var autoUploadMb, out error)
            || !TryInt(AutoDownloadMb, 0, 102400, "自动下载阈值", out var autoDownloadMb, out error))
        {
            return false;
        }

        if (target >= trigger)
        {
            error = "自动清理目标水位必须小于触发水位。";
            StorageValidationText.Text = error;
            StorageValidationText.Visibility = Visibility.Visible;
            return false;
        }

        var current = _app.CurrentSettings;
        var selectedGroup = SelectedTagOrContent(SelectGroupOnOpen);
        result = current with
        {
            RunAtStartup = Checked(RunAtStartup),
            RunAsAdmin = Checked(RunAsAdmin),
            ShowTrayIcon = Checked(ShowTrayIcon),
            ShowTaskbarIcon = Checked(ShowTaskbarIcon),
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
            IgnoredApplications = _ignoredApps.ToArray(),
            ClickAction = SelectedContent(ClickAction),
            MiddleClickAction = SelectedContent(MiddleClick),
            CopyPlain = Checked(CopyPlain),
            CopyThenHideWindow = Checked(CopyThenHide),
            PastePlain = Checked(PastePlain),
            PasteFilesAsPath = Checked(PasteFilesAsPath),
            HoverPreview = Checked(HoverPreview),
            HoverPreviewDelayMs = int.TryParse(SelectedTagOrContent(HoverDelay), out var hd) ? hd : 500,
            SpacePreview = Checked(SpacePreview),
            ShowOriginalPreview = Checked(OriginalPreview),
            AutoFavorite = Checked(AutoFavorite),
            UpdateOnReuse = Checked(UpdateOnReuse),
            AlwaysShowCardActions = Checked(AlwaysActions),
            CopySound = Checked(CopySound),
            FileCardItemLimit = fileItemLimit,
            ConfirmDelete = Checked(ConfirmDelete),
            DeleteFavoriteItems = Checked(DeleteFavorites),
            DeleteFavoriteConfirm = Checked(DeleteFavoriteConfirm),
            DeleteFavoriteItemsOnlyInFavoriteGroup = Checked(FavoriteScopeOnly),
            DeletePinnedItems = Checked(DeletePinned),
            DeletePinnedConfirm = Checked(DeletePinnedConfirm),
            WindowPosition = SelectedContent(WindowPosition),
            ScrollToTopOnOpen = Checked(ScrollToTopOnOpen),
            FocusSearchOnOpen = Checked(FocusSearch),
            ClearSearchOnHide = Checked(ClearSearch),
            DefaultSort = SelectedContent(DefaultSort),
            SelectRangeOnOpen = SelectedTagOrContent(SelectRangeOnOpen),
            SelectCategoryOnOpen = SelectedTagOrContent(SelectCategoryOnOpen),
            SelectGroupOnOpen = string.IsNullOrWhiteSpace(selectedGroup) ? current.SelectGroupOnOpen : selectedGroup,
            DockGlassBlurRadius = (int)Math.Round(DockGlassBlurSlider.Value),
            DockGlassTintOpacity = (int)Math.Round(DockGlassTintSlider.Value),
            PreviewGlassBlurRadius = (int)Math.Round(PreviewGlassBlurSlider.Value),
            PreviewGlassTintOpacity = (int)Math.Round(PreviewGlassTintSlider.Value),
            RetentionValue = retentionValue,
            RetentionUnit = unit,
            MaxCount = maxCount,
            LocalQuotaBytes = quotaMb == 0 ? 0 : quotaMb * 1024L * 1024L,
            QuotaTriggerPercent = trigger,
            QuotaTargetPercent = target,
            SyncEnabled = Checked(SyncEnabled),
            LanEnabled = Checked(LanEnabled),
            AutoWriteClipboard = Checked(AutoWriteClipboard),
            SyncSensitive = Checked(SyncSensitive),
            AutoUploadMb = autoUploadMb,
            AutoDownloadMb = autoDownloadMb,
            AutoCheckUpdates = Checked(AutoCheckUpdates),
            AutoDownloadUpdates = Checked(AutoDownloadUpdates),
            UpdateFrequency = SelectedTagOrContent(UpdateFrequency)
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
            await RefreshStorageAsync();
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

    private void UpdateGlassValueTexts()
    {
        DockGlassBlurValueText.Text = ((int)Math.Round(DockGlassBlurSlider.Value)).ToString();
        DockGlassTintValueText.Text = $"{(int)Math.Round(DockGlassTintSlider.Value)}%";
        PreviewGlassBlurValueText.Text = ((int)Math.Round(PreviewGlassBlurSlider.Value)).ToString();
        PreviewGlassTintValueText.Text = $"{(int)Math.Round(PreviewGlassTintSlider.Value)}%";
    }

    private void GlassSlider_ValueChanged(object sender, RoutedPropertyChangedEventArgs<double> e)
    {
        if (!IsLoaded || _loading) return;
        UpdateGlassValueTexts();
        if (sender == PreviewGlassBlurSlider || sender == PreviewGlassTintSlider)
            _app.PreviewDetailGlass((int)Math.Round(PreviewGlassBlurSlider.Value), (int)Math.Round(PreviewGlassTintSlider.Value));
        else
            _app.PreviewDockGlass((int)Math.Round(DockGlassBlurSlider.Value), (int)Math.Round(DockGlassTintSlider.Value));
        _debounceTimer.Stop();
        _debounceTimer.Start();
    }

    private void GlassSlider_PreviewMouseWheel(object sender, MouseWheelEventArgs e)
    {
        if (sender is not Slider slider) return;
        e.Handled = true;
        var step = e.Delta > 0 ? 2 : -2;
        slider.Value = Math.Clamp(Math.Round(slider.Value) + step, slider.Minimum, slider.Maximum);
    }

    private async void ResetGlass_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { CommandParameter: Slider slider, Tag: int defaultValue }) return;
        slider.Value = defaultValue;
        _debounceTimer.Stop();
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

    // --- Hotkey Recorder ---

    private void OpenShortcutRecorder_Click(object sender, RoutedEventArgs e) => BeginShortcutRecording(OpenShortcutRecorder);
    private void SettingsShortcutRecorder_Click(object sender, RoutedEventArgs e) => BeginShortcutRecording(SettingsShortcutRecorder);

    private void BeginShortcutRecording(Button target)
    {
        CancelShortcutRecording();
        _recordingTarget = target;
        target.Content = "按下快捷键 (Esc取消)";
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

        ShortcutHint.Text = "点击录制按钮后直接按下 Ctrl / Alt / Shift / Win 组合键，按 Esc 取消；Alt 组合键会自动抑制目标窗口菜单栏激活。";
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
            .Select((name, i) => new OrderItemModel(
                name,
                $"#{i + 1}",
                i > 0,
                i < _captureOrder.Count - 1,
                i == 0 ? Visibility.Collapsed : Visibility.Visible))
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

    // --- Ignored Apps & Recent Quick-Add Chips ---

    private void BindIgnoredApps()
    {
        IgnoredAppsList.ItemsSource = _ignoredApps.ToArray();
        IgnoredAppsEmptyText.Visibility = _ignoredApps.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        BindRecentSourceAppChips();
    }

    private async Task RefreshRecentSourceAppsAsync()
    {
        try
        {
            _recentSources = await _store.GetSourceApplicationsAsync();
            BindRecentSourceAppChips();
        }
        catch { }
    }

    private void BindRecentSourceAppChips()
    {
        var selfExe = Path.GetFileName(Environment.ProcessPath ?? string.Empty);
        var chips = _recentSources
            .Where(s => !string.IsNullOrWhiteSpace(s.Id)
                && !string.Equals(s.Id, selfExe, StringComparison.OrdinalIgnoreCase)
                && !_ignoredApps.Contains(s.Id, StringComparer.OrdinalIgnoreCase))
            .Take(8)
            .Select(s => new RecentAppChipModel(s.Id, $"+ {s.Name}"))
            .ToArray();
        RecentSourceAppsList.ItemsSource = chips;
        RecentSourceAppsPanel.Visibility = chips.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    private async void QuickAddRecentApp_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button { Tag: string appId })
            await AddIgnoredAppAsync(appId);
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

    // --- Groups Meta ---

    private async Task RefreshGroupsMetaAsync()
    {
        try
        {
            var groups = await _store.GetGroupsAsync();
            var visible = groups.Where(g => !g.IsHidden).ToArray();
            GroupSummarySubtitle.Text = groups.Count == 0
                ? "当前无自定义分组，可创建并按主题归类剪贴板内容"
                : $"当前共 {groups.Count} 个分组（{visible.Length} 个显示中）";

            var wasLoading = _loading;
            _loading = true;
            try
            {
                SelectGroupOnOpen.Items.Clear();
                SelectGroupOnOpen.Items.Add(new ComboBoxItem { Content = "保持上次分组", Tag = "preserve" });
                SelectGroupOnOpen.Items.Add(new ComboBoxItem { Content = "不指定分组", Tag = "all" });
                foreach (var g in visible)
                    SelectGroupOnOpen.Items.Add(new ComboBoxItem { Content = g.Name, Tag = g.Id });

                var target = _app.CurrentSettings.SelectGroupOnOpen;
                if (target != "preserve" && target != "all" && !visible.Any(g => g.Id == target))
                    SelectGroupOnOpen.Items.Add(new ComboBoxItem { Content = "已删除或已隐藏的分组", Tag = target });
                SelectByTagOrContent(SelectGroupOnOpen, target);
            }
            finally
            {
                _loading = wasLoading;
            }
        }
        catch { }
    }

    private async void ManageGroups_Click(object sender, RoutedEventArgs e)
    {
        ManagementWindows.ShowGroupManager(_app, this);
        await RefreshGroupsMetaAsync();
    }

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
                "仅恢复设置项与窗口高度，不删除剪贴板历史、同步收据或密钥。",
                "重置设置",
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

    // --- Storage (1:1 macOS 5-color breakdown bar) ---

    private async void CleanExpired_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            await _app.RunExpirationCleanupNowAsync();
            await RefreshStorageAsync();
            CacheCleanupFeedback.Text = "已按当前保留策略与配额执行一次清理检查。";
            CacheCleanupFeedback.Visibility = Visibility.Visible;
        }
        catch (Exception ex) { Error(ex.Message); }
    }

    private async void CleanCaches_Click(object sender, RoutedEventArgs e)
    {
        CleanCachesBtn.IsEnabled = false;
        CleanCachesBtn.Content = "正在清理…";
        try
        {
            var count = await _store.CleanLocalCachesAsync();
            BitmapMemoryCache.Invalidate();
            await RefreshStorageAsync();
            CacheCleanupFeedback.Text = $"已清理 {count} 个缓存文件；原图、文件与数据库保持完整。";
            CacheCleanupFeedback.Visibility = Visibility.Visible;
        }
        catch (Exception ex) { Error(ex.Message); }
        finally
        {
            CleanCachesBtn.Content = "清理可再生成缓存";
            CleanCachesBtn.IsEnabled = true;
        }
    }

    private void OpenData_Click(object sender, RoutedEventArgs e) => OpenDirectory(_app.DataRoot);
    private void OpenLogs_Click(object sender, RoutedEventArgs e) => OpenDirectory(Path.Combine(_app.DataRoot, "logs"));

    private async Task RefreshStorageAsync()
    {
        try
        {
            var s = await _store.GetStorageSnapshotAsync();
            var settings = _app.CurrentSettings;
            var quota = settings.LocalQuotaBytes;
            var limitMb = quota / 1024L / 1024L;
            var rawTotal = s.TotalBytes;

            if (quota > 0)
            {
                var pct = rawTotal * 100.0 / quota;
                var limitText = limitMb >= 1024 && limitMb % 1024 == 0 ? $"{limitMb / 1024} GB" : $"{limitMb} MB";
                StorageTotalLabel.Text = $"{FormatBytes(rawTotal)} / {limitText}";

                var tint = pct >= 100
                    ? Color.FromRgb(0xFF, 0x3B, 0x30)
                    : (pct >= settings.QuotaTriggerPercent ? Color.FromRgb(0xFF, 0x95, 0x00) : Color.FromRgb(0x00, 0x7A, 0xFF));
                StoragePercentText.Text = FormatPercent(pct, rawTotal);
                StoragePercentText.Foreground = UiHelpers.FrozenBrush(tint);
                StoragePercentBadge.Background = UiHelpers.FrozenBrush(Color.FromArgb(0x20, tint.R, tint.G, tint.B));
                StorageBar.Value = Math.Min(100, pct);
                StorageBar.Foreground = UiHelpers.FrozenBrush(tint);
                StorageQuotaHintText.Text = $"已占配额 {FormatPercent(pct, rawTotal)} · 达到 {settings.QuotaTriggerPercent:0.##}% 自动清理至 {settings.QuotaTargetPercent:0.##}%（共 {s.ItemCount} 条记录）";
                StorageQuotaBarPanel.Visibility = Visibility.Visible;
            }
            else
            {
                StorageTotalLabel.Text = FormatBytes(rawTotal);
                StoragePercentText.Text = "不限上限";
                StoragePercentText.Foreground = (Brush)Resources["MacSecondaryText"];
                StoragePercentBadge.Background = (Brush)Resources["MacChipBg"];
                StorageQuotaBarPanel.Visibility = Visibility.Collapsed;
            }

            // 1:1 macOS 五色分段占比条形图
            var segments = new (string Name, long Bytes, Color Color)[]
            {
                ("数据库", s.DatabaseBytes, Color.FromRgb(0x00, 0x7A, 0xFF)),
                ("图片与文件", s.ContentBytes, Color.FromRgb(0x34, 0xC7, 0x59)),
                ("缩略图", s.ThumbnailBytes, Color.FromRgb(0x30, 0xB0, 0xC7)),
                ("云端缓存", s.CloudPreviewBytes, Color.FromRgb(0xFF, 0x95, 0x00)),
                ("应用图标", s.AppIconBytes, Color.FromRgb(0xAF, 0x52, 0xDE)),
            };

            StorageSegmentGrid.Children.Clear();
            StorageSegmentGrid.ColumnDefinitions.Clear();
            StorageLegendPanel.Children.Clear();

            var nonEmpty = segments.Where(seg => seg.Bytes > 0).ToArray();
            if (nonEmpty.Length > 0 && rawTotal > 0)
            {
                for (var i = 0; i < nonEmpty.Length; i++)
                {
                    StorageSegmentGrid.ColumnDefinitions.Add(new ColumnDefinition
                    {
                        Width = new GridLength(Math.Max(0.015, (double)nonEmpty[i].Bytes / rawTotal), GridUnitType.Star)
                    });
                    var bar = new Border
                    {
                        Background = UiHelpers.FrozenBrush(nonEmpty[i].Color),
                        CornerRadius = new CornerRadius(2),
                        Margin = new Thickness(i == 0 ? 0 : 1, 0, 0, 0)
                    };
                    Grid.SetColumn(bar, i);
                    StorageSegmentGrid.Children.Add(bar);
                }
            }

            foreach (var seg in segments)
            {
                var share = rawTotal > 0 ? $" ({FormatPercent(seg.Bytes * 100.0 / rawTotal, seg.Bytes)})" : string.Empty;
                var row = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 0, 14, 4) };
                row.Children.Add(new Ellipse
                {
                    Width = 7,
                    Height = 7,
                    Fill = UiHelpers.FrozenBrush(seg.Color),
                    VerticalAlignment = VerticalAlignment.Center,
                    Margin = new Thickness(0, 0, 5, 0)
                });
                row.Children.Add(new TextBlock
                {
                    Text = $"{seg.Name} {FormatBytes(seg.Bytes)}{share}",
                    FontSize = 11,
                    Foreground = (Brush)Resources["MacSecondaryText"],
                    VerticalAlignment = VerticalAlignment.Center
                });
                StorageLegendPanel.Children.Add(row);
            }
        }
        catch { }
    }

    private static string FormatPercent(double percent, long bytes)
    {
        if (bytes <= 0 || percent <= 0) return "0%";
        if (percent < 0.1) return "<0.1%";
        if (percent < 10) return $"{percent:0.0}%";
        return $"{Math.Round(percent):0}%";
    }

    // --- Sync Hero, Embedded Peers & Go Hub ---

    private async Task RefreshSyncOverviewAsync()
    {
        try
        {
            var settings = _app.CurrentSettings;
            var state = await _app.GetSyncStateAsync();
            var peers = await _store.GetPeersAsync();
            var onlineIds = _app.OnlinePeerIds;
            var onlineLan = _app.OnlinePeerCount;
            var port = _app.LocalPort;

            var spaceTitle = string.IsNullOrWhiteSpace(state.SpaceName) ? "我的同步空间" : state.SpaceName;
            HeroSpaceName.Text = spaceTitle;
            if (!SpaceNameBox.IsKeyboardFocusWithin) SpaceNameBox.Text = spaceTitle;
            HeroEpochBadge.Text = $"Epoch #{state.KeyEpoch}";
            HeroSpaceIdText.Text = state.SpaceId;
            RotateKeyTitle.Text = $"轮换空间密钥（Epoch #{state.KeyEpoch}）";

            var devShort = _app.Identity.DeviceId.Length > 8 ? _app.Identity.DeviceId[..8] : _app.Identity.DeviceId;
            var pinShort = _app.LocalTlsSpkiPin.Length > 12 ? _app.LocalTlsSpkiPin[..12] : _app.LocalTlsSpkiPin;
            HeroDeviceMetaText.Text = $"本机 ID {devShort} · 端口 {port} · TLS {pinShort}…";

            HeroSyncGlyph.Glyph = settings.SyncEnabled ? "Wifi" : "WifiOff";
            HeroSyncIconBadge.Background = settings.SyncEnabled
                ? new LinearGradientBrush(Color.FromRgb(0x1C, 0x92, 0xFF), Color.FromRgb(0x00, 0x72, 0xE6), 90)
                : UiHelpers.FrozenBrush(Color.FromRgb(0x8E, 0x8E, 0x93));

            // 局域网状态胶囊
            if (!settings.SyncEnabled)
                StylePill(LanStatusPill, LanStatusPillText, "同步已关闭", Color.FromArgb(0x20, 0x80, 0x80, 0x80), Color.FromRgb(0x6E, 0x6E, 0x73));
            else if (!settings.LanEnabled)
                StylePill(LanStatusPill, LanStatusPillText, "局域网已关闭", Color.FromArgb(0x20, 0x80, 0x80, 0x80), Color.FromRgb(0x6E, 0x6E, 0x73));
            else if (onlineLan > 0)
                StylePill(LanStatusPill, LanStatusPillText, $"● 局域网 {onlineLan} 台在线", Color.FromArgb(0x20, 0x24, 0xB4, 0x4E), Color.FromRgb(0x1E, 0x9E, 0x42));
            else
                StylePill(LanStatusPill, LanStatusPillText, "● 局域网 0 台在线", Color.FromArgb(0x1F, 0x00, 0x7A, 0xFF), Color.FromRgb(0x00, 0x7A, 0xFF));

            // Go Hub 状态胶囊
            if (!settings.EffectiveHubEnabled)
                StylePill(HubStatusPill, HubStatusPillText, "Go Hub 未配置", Color.FromArgb(0x20, 0x80, 0x80, 0x80), Color.FromRgb(0x6E, 0x6E, 0x73));
            else if (_app.HubConnectionState == HubConnectionState.Connected)
                StylePill(HubStatusPill, HubStatusPillText, "● Go Hub 已连接", Color.FromArgb(0x20, 0x24, 0xB4, 0x4E), Color.FromRgb(0x1E, 0x9E, 0x42));
            else if (_app.HubConnectionState == HubConnectionState.Connecting)
                StylePill(HubStatusPill, HubStatusPillText, "● Go Hub 连接中", Color.FromArgb(0x1F, 0x00, 0x7A, 0xFF), Color.FromRgb(0x00, 0x7A, 0xFF));
            else
                StylePill(HubStatusPill, HubStatusPillText, "● Go Hub 重连中", Color.FromArgb(0x22, 0xFF, 0x95, 0x00), Color.FromRgb(0xD9, 0x77, 0x06));

            // 页内已配对设备列表
            var canLan = settings.EffectiveLanEnabled;
            var pairedModels = peers.Select((p, idx) =>
            {
                var online = !p.IsRevoked && onlineIds.Contains(p.DeviceId);
                var statusColor = p.IsRevoked
                    ? Color.FromRgb(0xFF, 0x3B, 0x30)
                    : (online ? Color.FromRgb(0x1E, 0x9E, 0x42) : Color.FromRgb(0x6E, 0x6E, 0x73));
                var endpoint = !string.IsNullOrWhiteSpace(p.Host) && p.Port is > 0 ? $" · {p.Host}:{p.Port}" : string.Empty;
                return new PairedPeerItemModel(
                    DeviceId: p.DeviceId,
                    DeviceName: p.DeviceName,
                    PlatformGlyph: PlatformGlyph(p.Platform),
                    IconBrush: UiHelpers.FrozenBrush(statusColor),
                    StatusText: p.IsRevoked ? "已撤销" : (online ? "在线" : "离线"),
                    BadgeBg: UiHelpers.FrozenBrush(Color.FromArgb(0x1F, statusColor.R, statusColor.G, statusColor.B)),
                    BadgeFg: UiHelpers.FrozenBrush(statusColor),
                    DetailText: FormatPlatformName(p.Platform) + endpoint,
                    ActiveButtonsVisibility: p.IsRevoked ? Visibility.Collapsed : Visibility.Visible,
                    RestoreButtonVisibility: p.IsRevoked ? Visibility.Visible : Visibility.Collapsed,
                    CanReconnect: canLan,
                    DividerVisibility: idx == 0 ? Visibility.Collapsed : Visibility.Visible);
            }).ToArray();

            PairedPeersList.ItemsSource = pairedModels;
            PairedPeersEmptyText.Visibility = pairedModels.Length == 0 ? Visibility.Visible : Visibility.Collapsed;

            // 页内附近未配对设备列表
            var nearby = _app.GetNearbyPeers()
                .Where(d => !string.Equals(d.SpaceId, state.SpaceId, StringComparison.OrdinalIgnoreCase))
                .Select((d, idx) => new NearbyPeerItemModel(
                    d.Name,
                    PlatformGlyph(d.Platform),
                    $"{FormatPlatformName(d.Platform)} · 端口 {d.Port}",
                    idx == 0 ? Visibility.Collapsed : Visibility.Visible))
                .ToArray();
            NearbyPeersList.ItemsSource = nearby;
            NearbyPeersSection.Visibility = nearby.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        }
        catch { }
    }

    private async void ScanNearby_Click(object sender, RoutedEventArgs e)
    {
        ToolbarScanNearbyBtn.IsEnabled = false;
        ToolbarScanNearbyText.Text = "扫描中…";
        try
        {
            _app.ForceReconnect();
            await Task.Delay(700);
            await RefreshSyncOverviewAsync();
        }
        finally
        {
            ToolbarScanNearbyText.Text = "扫描附近设备";
            UpdateDependentControlStates();
        }
    }

    private async void CopySpaceId_Click(object sender, RoutedEventArgs e)
    {
        if (string.IsNullOrWhiteSpace(HeroSpaceIdText.Text)) return;
        try
        {
            await _app.CopyTextWithOriginAsync(HeroSpaceIdText.Text, "space-id-copy");
            CopySpaceIdBtn.Content = "✓ 已复制";
            await Task.Delay(1600);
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
            ShowInlineFeedback(SpaceNameFeedback, $"已保存空间名称「{saved}」", isError: false);
        }
        catch (Exception ex) { ShowInlineFeedback(SpaceNameFeedback, ex.Message, isError: true); }
        finally { SaveSpaceNameBtn.IsEnabled = true; }
    }

    private async void SaveDeviceName_Click(object sender, RoutedEventArgs e)
    {
        SaveDeviceNameBtn.IsEnabled = false;
        try
        {
            await _app.UpdateDeviceNameAsync(DeviceNameBox.Text);
            DeviceNameBox.Text = _app.Identity.DeviceName;
            ShowInlineFeedback(DeviceNameFeedback, $"已保存设备名称「{_app.Identity.DeviceName}」", isError: false);
            await RefreshSyncOverviewAsync();
        }
        catch (Exception ex) { ShowInlineFeedback(DeviceNameFeedback, ex.Message, isError: true); }
        finally { SaveDeviceNameBtn.IsEnabled = true; }
    }

    private async void ForceReconnect_Click(object sender, RoutedEventArgs e)
    {
        _app.ForceReconnect();
        ShowSaveStatus("已触发局域网与 Go Hub 重连");
        await RefreshSyncOverviewAsync();
    }

    private async void OpenQrPairing_Click(object sender, RoutedEventArgs e) => await OpenPairingDialogAsync(0);
    private async void OpenJoinPairing_Click(object sender, RoutedEventArgs e) => await OpenPairingDialogAsync(1);
    private async void JoinNearbyPeer_Click(object sender, RoutedEventArgs e) => await OpenPairingDialogAsync(1);

    private async Task OpenPairingDialogAsync(int initialTab)
    {
        var paired = DialogSupport.ShowPairingDialog(_app, _store, this, initialTab);
        if (paired)
        {
            _settings = _app.CurrentSettings;
            LoadSettings(_settings);
            HubToken.Text = await _app.ReadCurrentHubTokenAsync();
        }
        await RefreshSyncOverviewAsync();
    }

    private async void ReconnectPeer_Click(object sender, RoutedEventArgs e)
    {
        _app.ForceReconnect();
        ShowInlineFeedback(PeerActionFeedback, "已触发局域网设备重连。", isError: false);
        await RefreshSyncOverviewAsync();
    }

    private async void RevokePeer_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: string deviceId }) return;
        try
        {
            await _app.RevokePeerAsync(deviceId);
            ShowInlineFeedback(PeerActionFeedback, "已撤销该设备同步权限，建议在下方轮换空间密钥以彻底隔离历史密钥。", isError: false);
            await RefreshSyncOverviewAsync();
        }
        catch (Exception ex) { ShowInlineFeedback(PeerActionFeedback, "撤销失败：" + ex.Message, isError: true); }
    }

    private async void RestorePeer_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: string deviceId }) return;
        try
        {
            await _app.RestorePeerAsync(deviceId);
            ShowInlineFeedback(PeerActionFeedback, "已恢复该设备的同步权限。", isError: false);
            await RefreshSyncOverviewAsync();
        }
        catch (Exception ex) { ShowInlineFeedback(PeerActionFeedback, "恢复失败：" + ex.Message, isError: true); }
    }

    private async void HubEnabled_Click(object sender, RoutedEventArgs e)
    {
        if (_loading) return;
        UpdateDependentControlStates();
        var wantEnabled = HubEnabled.IsChecked == true;
        if (!wantEnabled)
        {
            var next = _app.CurrentSettings with { HubEnabled = false };
            await _app.ApplySettingsAsync(next);
            _settings = next;
            ShowInlineFeedback(HubFeedbackText, "已关闭 Go Hub 中转（局域网直连保持在线）。", isError: false);
            await RefreshSyncOverviewAsync();
            return;
        }

        var url = EmptyToNull(HubUrl.Text);
        var token = HubToken.Text.Trim();
        if (url is not null && token.Length > 0 && Uri.TryCreate(url, UriKind.Absolute, out var uri) && uri.Scheme == Uri.UriSchemeHttps)
            await SaveAndTestHubAsync();
        else
            ShowInlineFeedback(HubFeedbackText, "请填写 Hub 地址与访问凭证后点击「保存并测试连接」。", isError: false);
    }

    private async void CopyHubToken_Click(object sender, RoutedEventArgs e)
    {
        var token = HubToken.Text.Trim();
        if (string.IsNullOrEmpty(token)) return;
        try
        {
            await _app.CopyHubTokenAsync(token);
            CopyHubTokenBtn.Content = "✓ 已复制";
            await Task.Delay(1600);
            CopyHubTokenBtn.Content = "复制";
        }
        catch (Exception ex) { Error(ex.Message); }
    }

    private async void SaveHub_Click(object sender, RoutedEventArgs e) => await SaveAndTestHubAsync();

    private async Task SaveAndTestHubAsync()
    {
        SaveHubBtn.IsEnabled = false;
        SaveHubBtn.Content = "正在测试…";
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
                throw new InvalidDataException("证书指纹格式无效（需 32 字节 Base64URL SPKI 指纹）。");

            await _app.ConfigureHubAsync(uri, cleanToken, pin);
            _loading = true;
            HubEnabled.IsChecked = true;
            _loading = false;
            _settings = _app.CurrentSettings;
            UpdateDependentControlStates();

            var health = await _app.ValidateHubHealthAsync();
            var devices = await _app.ListHubDevicesAsync();
            var used = FormatBytes(devices.HubStatus?.UsedBytes ?? 0);
            var maxBytes = FormatBytes(Math.Max(health.Quota?.MaxBytes ?? 0, devices.HubStatus?.MaxBytes ?? 0));
            var deviceCount = devices.Devices?.Count ?? 0;
            var verText = string.IsNullOrWhiteSpace(health.ServerVersion) ? $"协议 v{health.ProtocolVersion}" : $"服务端 v{health.ServerVersion}";
            ShowInlineFeedback(HubFeedbackText, $"连接成功：{verText} · 已登记设备 {deviceCount} 台 · 已用 {used} / {maxBytes}", isError: false);
            await RefreshSyncOverviewAsync();
        }
        catch (Exception ex)
        {
            ShowInlineFeedback(HubFeedbackText, "连接失败：" + ex.Message, isError: true);
        }
        finally
        {
            SaveHubBtn.Content = "保存并测试连接";
            SaveHubBtn.IsEnabled = true;
        }
    }

    private void CloudManager_Click(object sender, RoutedEventArgs e) => _app.ShowCloudStatus(this);

    private async void DisconnectHub_Click(object sender, RoutedEventArgs e)
    {
        if (MessageBox.Show(
                this,
                "确定断开自建 Go Hub 吗？断开后将清除本机保存的 Hub 地址与凭证，局域网直连保持在线。",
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
            UpdateDependentControlStates();
            ShowInlineFeedback(HubFeedbackText, "已断开 Go Hub（局域网直连保持在线）。", isError: false);
            await RefreshSyncOverviewAsync();
        }
        catch (Exception ex) { Error(ex.Message); }
    }

    private async void RotateKey_Click(object sender, RoutedEventArgs e)
    {
        if (MessageBox.Show(
                this,
                "将把当前同步空间密钥升级至下一代次。\n\n若已配置 Go Hub，将先原子清空云端旧代次密文再提交本机；在线局域网设备会立即接收新密钥，离线设备上线后自动补发。",
                "确认轮换空间密钥",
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
                $"密钥轮换完成，当前纪元：Epoch #{epoch}。" + (handoff is null ? string.Empty : "\n\n新 Hub Token 已保存并显示为待交接，请复制后更新 Hub 配置。"),
                "轮换完成", MessageBoxButton.OK, MessageBoxImage.Information);
        }
        catch (Exception ex) { Error(ex.Message); }
    }

    private async void ResetCloudSpace_Click(object sender, RoutedEventArgs e)
    {
        if (MessageBox.Show(
                this,
                "此操作会立即物理删除 Go Hub 上当前空间的全部云端记录与附件密文。本机已保存的本地历史不会被删除，且旧历史不会自动重新上传到云端。",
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
            MessageBox.Show(this, "已清空云端历史与附件；本机历史不受影响，后续新复制内容将正常同步。", "清空完成", MessageBoxButton.OK, MessageBoxImage.Information);
        }
        catch (Exception ex) { Error(ex.Message); }
    }

    private async void LeaveSpace_Click(object sender, RoutedEventArgs e)
    {
        if (MessageBox.Show(
                this,
                "将断开当前同步空间与所有已配对设备，并自动生成新的独立同步空间；本地已收录的剪贴板历史不会被删除。",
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
            MessageBox.Show(this, "已离开旧空间并创建全新本地空间，本地剪贴板历史已完整保留。", "已离开空间", MessageBoxButton.OK, MessageBoxImage.Information);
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

    private void RefreshUpdateUi()
    {
        var upd = _app.AvailableUpdate;
        var ready = _app.IsUpdateReady;
        var busy = _app.IsUpdateBusy;
        CheckUpdateBtn.IsEnabled = !busy;
        InstallUpdateBtn.Visibility = upd is not null ? Visibility.Visible : Visibility.Collapsed;
        SkipUpdateBtn.Visibility = upd is not null ? Visibility.Visible : Visibility.Collapsed;
        if (upd is not null)
        {
            var downloading = _app.IsUpdateDownloading;
            InstallUpdateBtn.Content = downloading
                ? "取消下载"
                : ready ? $"立即重启更新 (v{upd.VersionText})" : $"下载并更新 (v{upd.VersionText})";
            InstallUpdateBtn.IsEnabled = !busy || downloading;
            // 下载中允许直接跳过（自动中止下载并清理缓存），仅在检查清单期间禁用
            SkipUpdateBtn.IsEnabled = !busy || downloading;
            UpdateNotesCard.Visibility = string.IsNullOrWhiteSpace(upd.Notes) ? Visibility.Collapsed : Visibility.Visible;
            UpdateNotesText.Text = upd.Notes;
        }
        else
        {
            UpdateNotesCard.Visibility = Visibility.Collapsed;
        }

        if (_app.UpdateDownloadPercent is { } pct)
        {
            UpdateProgress.Visibility = Visibility.Visible;
            UpdateProgress.Value = pct;
        }
        else
        {
            UpdateProgress.Visibility = Visibility.Collapsed;
        }
        UpdateStatus.Text = _app.UpdateStatusMessage;

        var skipped = _app.CurrentSettings.SkippedVersion;
        if (!string.IsNullOrWhiteSpace(skipped))
        {
            SkippedVersionRow.Visibility = Visibility.Visible;
            SkippedVersionText.Text = $"已跳过版本：{skipped}";
        }
        else
        {
            SkippedVersionRow.Visibility = Visibility.Collapsed;
        }
    }

    private async void CheckUpdate_Click(object sender, RoutedEventArgs e)
    {
        await _app.CheckForUpdatesAsync(manual: true);
        RefreshUpdateUi();
    }

    private async void InstallUpdate_Click(object sender, RoutedEventArgs e)
    {
        if (_app.IsUpdateDownloading)
        {
            _app.CancelUpdateDownload();
            RefreshUpdateUi();
            return;
        }
        await _app.InstallAvailableUpdateAsync();
        RefreshUpdateUi();
    }

    private void SkipUpdate_Click(object sender, RoutedEventArgs e)
    {
        _app.SkipAvailableUpdate();
        RefreshUpdateUi();
    }

    private void ClearSkippedVersion_Click(object sender, RoutedEventArgs e)
    {
        _app.ClearSkippedUpdateVersion();
        RefreshUpdateUi();
    }

    private void OpenGitHub_Click(object sender, RoutedEventArgs e) =>
        Process.Start(new ProcessStartInfo("https://github.com/git-blame-cat/PurePaste") { UseShellExecute = true });

    // --- Helpers ---

    private static string PlatformGlyph(string? platform) => UiHelpers.PlatformToGlyph(platform ?? string.Empty);

    private static string FormatPlatformName(string? platform) => (platform ?? string.Empty).ToLowerInvariant() switch
    {
        "macos" => "macOS",
        "windows" => "Windows",
        "android" => "Android",
        _ => string.IsNullOrWhiteSpace(platform) ? "未知设备" : platform
    };

    private static void StylePill(Border pill, TextBlock label, string text, Color bg, Color fg)
    {
        pill.Background = UiHelpers.FrozenBrush(bg);
        label.Text = text;
        label.Foreground = UiHelpers.FrozenBrush(fg);
    }

    private static void ShowInlineFeedback(TextBlock target, string text, bool isError)
    {
        target.Text = text;
        target.Foreground = UiHelpers.FrozenBrush(isError ? Color.FromRgb(0xFF, 0x3B, 0x30) : Color.FromRgb(0x1E, 0x9E, 0x42));
        target.Visibility = Visibility.Visible;
    }

    private static bool Checked(CheckBox box) => box.IsChecked == true;

    private static string SelectedContent(ComboBox box) =>
        (box.SelectedItem as ComboBoxItem)?.Content?.ToString() ?? box.Text;

    private static string SelectedTagOrContent(ComboBox box) =>
        (box.SelectedItem as ComboBoxItem)?.Tag?.ToString()
        ?? (box.SelectedItem as ComboBoxItem)?.Content?.ToString()
        ?? box.Text;

    private static void SelectByContent(ComboBox box, string value)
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

    private static void SelectByTagOrContent(ComboBox box, string value)
    {
        foreach (var item in box.Items.OfType<ComboBoxItem>())
        {
            var tag = item.Tag?.ToString();
            if (string.Equals(tag, value, StringComparison.Ordinal)
                || string.Equals(item.Content?.ToString(), value, StringComparison.Ordinal))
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
    private static string FormatBytes(long value) => UiHelpers.FormatBytes(value);
    private void Error(string message) => MessageBox.Show(this, message, "PurePaste", MessageBoxButton.OK, MessageBoxImage.Error);

    private static void OpenDirectory(string path)
    {
        Directory.CreateDirectory(path);
        Process.Start(new ProcessStartInfo("explorer.exe", $"\"{path}\"") { UseShellExecute = true });
    }

    public sealed record OrderItemModel(string Name, string RankLabel, bool CanMoveUp, bool CanMoveDown, Visibility DividerVisibility);
    public sealed record RecentAppChipModel(string Id, string Label);
    public sealed record PairedPeerItemModel(
        string DeviceId,
        string DeviceName,
        string PlatformGlyph,
        Brush IconBrush,
        string StatusText,
        Brush BadgeBg,
        Brush BadgeFg,
        string DetailText,
        Visibility ActiveButtonsVisibility,
        Visibility RestoreButtonVisibility,
        bool CanReconnect,
        Visibility DividerVisibility);
    public sealed record NearbyPeerItemModel(
        string Name,
        string PlatformGlyph,
        string DetailText,
        Visibility DividerVisibility);
}
