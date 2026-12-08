using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Threading;
using Microsoft.Win32;
using Brush = System.Windows.Media.Brush;
using Color = System.Windows.Media.Color;
using PurePaste.Clipboard;
using PurePaste.Platform;
using PurePaste.Storage;
using PurePaste.Sync;

namespace PurePaste.Views;

public partial class DockWindow : Window, INotifyPropertyChanged
{
    internal const double ShadowPadX = 14;
    internal const double ShadowPadTop = 14;
    internal const double ShadowPadBottom = 10;
    private const double DockCornerRadius = 22;
    private const double BackdropBleed = 28;
    private const double MinVisualHeight = 250;
    private const double MaxVisualHeight = 680;

    private static readonly string[] Scopes = ["全部", "文本", "图片", "文件", "收藏"];
    private readonly ObservableCollection<ClipboardCardModel> _items = [];
    private readonly WindowsUiStore _uiStore;
    private readonly ClipboardCaptureService _capture;
    private readonly LocalMutationService _mutations;
    private readonly string _dataRoot;
    private RuntimeSettings _settings;
    private CancellationTokenSource? _reloadCancellation;
    private DispatcherTimer? _hoverTimer;
    private ClipboardCardModel? _hoverCard;
    private FrameworkElement? _hoverCardElement;
    private DockPreviewWindow? _previewWindow;
    private DispatcherTimer? _hoverCloseTimer;
    private DockGlassPopupWindow? _activePopover;
    private string? _activePopoverKey;
    private double _capturedStripTop;
    private bool _hasBackdropStrip;
    private double _lastDpiScaleX = 1.0;
    private double _lastDpiScaleY = 1.0;
    private IntPtr _returnForeground;
    private IntPtr _dockHwnd;
    private IntPtr _mouseHook;
    private Win32Native.LowLevelMouseProc? _mouseProc;
    private string _scope = "全部";
    private string? _groupId;
    private string? _sourceAppId;
    private string _sort;
    private string _imeCompositionText = string.Empty;
    private bool _searchOpen;
    private bool _isPinned;
    private bool _editing;
    private bool _ctrlPressed;
    private string? _copiedFeedbackItemId;
    private DispatcherTimer? _copiedFeedbackTimer;
    private double _cardShellWidth = 266;
    private double _cardShellHeight = 268;
    private GlobalShortcutService? _shortcuts;
    private IReadOnlyList<ClipboardGroupRow> _groups = [];
    private IReadOnlyList<SourceApplicationRow> _sources = [];

    public double CardShellWidth
    {
        get => _cardShellWidth;
        private set
        {
            if (Math.Abs(_cardShellWidth - value) < 0.5) return;
            _cardShellWidth = value;
            NotifyPropertyChanged();
        }
    }

    public double CardShellHeight
    {
        get => _cardShellHeight;
        private set
        {
            if (Math.Abs(_cardShellHeight - value) < 0.5) return;
            _cardShellHeight = value;
            NotifyPropertyChanged();
        }
    }

    public event PropertyChangedEventHandler? PropertyChanged;
    private void NotifyPropertyChanged([CallerMemberName] string? name = null) =>
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(name));

    public DockWindow(
        WindowsUiStore uiStore,
        ClipboardCaptureService capture,
        LocalMutationService mutations,
        RuntimeSettings settings,
        string dataRoot)
    {
        _uiStore = uiStore;
        _capture = capture;
        _mutations = mutations;
        _settings = settings;
        _dataRoot = dataRoot;
        _sort = settings.DefaultSort;
        InitializeComponent();
        TextCompositionManager.AddPreviewTextInputStartHandler(SearchBox, SearchBox_PreviewTextInputUpdate);
        TextCompositionManager.AddPreviewTextInputUpdateHandler(SearchBox, SearchBox_PreviewTextInputUpdate);
        TextCompositionManager.AddPreviewTextInputHandler(SearchBox, SearchBox_PreviewTextInputCommit);
        CardList.ItemsSource = _items;
        Height = Math.Clamp(settings.DockHeight, MinVisualHeight, MaxVisualHeight) + ShadowPadTop + ShadowPadBottom;
        ShowInTaskbar = settings.ShowTaskbarIcon;
        SourceInitialized += OnSourceInitialized;
        Closed += OnClosed;
        Loaded += async (_, _) =>
        {
            AppHost.SyncStatusUpdated += OnSyncStatusUpdated;
            AppHost.TransfersUpdated += OnSyncStatusUpdated;
            AppHost.UpdateStateChanged += OnUpdateStateChanged;
            ApplyChromeTheme();
            UpdateScopePills();
            UpdateSyncToolbarIcons();
            UpdateMoreMenuDot();
            UpdateActiveFilterChip();
            await ReloadFiltersAsync();
            await ReloadAsync();
        };
    }

    private App AppHost => (App)Application.Current;

    private void RunOnUi(Action action)
    {
        if (Dispatcher.CheckAccess()) action();
        else _ = Dispatcher.BeginInvoke(action);
    }

    private void OnSyncStatusUpdated() => RunOnUi(UpdateSyncToolbarIcons);
    private void OnUpdateStateChanged() => RunOnUi(UpdateMoreMenuDot);

    private void UpdateMoreMenuDot() =>
        MoreMenuUpdateDot.Visibility = AppHost.AvailableUpdate is not null ? Visibility.Visible : Visibility.Collapsed;

    private void UpdateSyncToolbarIcons()
    {
        var dark = WindowMaterialService.IsDarkMode();
        var mutedBrush = UiHelpers.FrozenBrush(dark
            ? Color.FromArgb(0x78, 0xFF, 0xFF, 0xFF)
            : Color.FromArgb(0x73, 0x17, 0x17, 0x17));
        var okBrush = UiHelpers.FrozenBrush(dark
            ? Color.FromRgb(0x49, 0xAA, 0x19)
            : Color.FromRgb(0x52, 0xC4, 0x1A));
        var activeBlueBrush = UiHelpers.FrozenBrush(Color.FromRgb(0x16, 0x77, 0xFF));
        var warnAmberBrush = UiHelpers.FrozenBrush(Color.FromRgb(0xF5, 0x9E, 0x0B));
        var errorRedBrush = UiHelpers.FrozenBrush(Color.FromRgb(0xFF, 0x4D, 0x4F));

        var lanEnabled = _settings.EffectiveLanEnabled;
        var hasLanOnline = lanEnabled && AppHost.OnlinePeerCount > 0;
        LanStatusIcon.Glyph = lanEnabled ? "Wifi" : "WifiOff";
        LanStatusIcon.IconBrush = hasLanOnline ? okBrush : mutedBrush;
        LanStatusDot.Visibility = Visibility.Collapsed;

        var cloudConfigured = _settings.EffectiveHubEnabled;
        CloudStatusIcon.Glyph = cloudConfigured ? "Cloud" : "CloudOff";
        CloudStatusIcon.IconBrush = !cloudConfigured
            ? mutedBrush
            : AppHost.HubConnectionState switch
            {
                HubConnectionState.Connected => okBrush,
                HubConnectionState.Connecting => activeBlueBrush,
                _ => warnAmberBrush,
            };
        CloudStatusDot.Visibility = cloudConfigured && AppHost.HubConnectionState == HubConnectionState.Disconnected
            ? Visibility.Visible
            : Visibility.Collapsed;

        // 传输中心状态（对齐 macOS DesktopSyncToolbarCluster：离线回补或活跃传输亮蓝点，存在失败亮红点）
        var transfers = AppHost.SnapshotTransfers();
        var isHubCatchingUp = cloudConfigured && AppHost.IsHubConnected && AppHost.HubLatestSeq > AppHost.HubAppliedSeq;
        var hasActiveTransfers = isHubCatchingUp || transfers.Any(t => t.State is "running" or "pending");
        var hasFailedTransfers = transfers.Any(t => t.State == "failed");
        TransfersIcon.IconBrush = hasActiveTransfers
            ? activeBlueBrush
            : (hasFailedTransfers ? errorRedBrush : mutedBrush);
        TransfersStatusDot.Fill = hasActiveTransfers ? activeBlueBrush : errorRedBrush;
        TransfersStatusDot.Visibility = (hasActiveTransfers || hasFailedTransfers)
            ? Visibility.Visible
            : Visibility.Collapsed;

        MoreMenuIcon.IconBrush = mutedBrush;
        UpdatePinVisual();
    }

    private void UpdatePinVisual()
    {
        var dark = WindowMaterialService.IsDarkMode();
        var mutedBrush = UiHelpers.FrozenBrush(dark
            ? Color.FromArgb(0x78, 0xFF, 0xFF, 0xFF)
            : Color.FromArgb(0x73, 0x17, 0x17, 0x17));
        PinIcon.Glyph = _isPinned ? "PinOff" : "Pin";
        PinIconRotation.Angle = _isPinned ? 0 : 45;
        PinIcon.IconBrush = _isPinned ? UiHelpers.FrozenBrush(Color.FromRgb(0x16, 0x77, 0xFF)) : mutedBrush;
        PinButton.Background = _isPinned ? UiHelpers.FrozenBrush(Color.FromArgb(0x26, 0x16, 0x77, 0xFF)) : Brushes.Transparent;
        PinButton.ToolTip = _isPinned ? "取消固定窗口（Ctrl+P）" : "固定窗口（Ctrl+P）";
    }

    private void ApplyChromeTheme()
    {
        var dark = WindowMaterialService.IsDarkMode();
        var allowGlass = WindowMaterialService.IsTransparencyAllowed();
        var primaryText = UiHelpers.FrozenBrush(dark ? Color.FromRgb(0xF5, 0xF5, 0xF5) : Color.FromRgb(0x17, 0x17, 0x17));
        Foreground = primaryText;

        DockShadowLayer.Background = UiHelpers.FrozenBrush(dark
            ? Color.FromRgb(0x1F, 0x20, 0x24)
            : Color.FromRgb(0xF5, 0xF7, 0xFA));
        DockGlassTintLayer.Background = LiquidGlassBackdrop.TintBrush(dark, allowGlass);
        DockInnerHighlight.BorderBrush = LiquidGlassBackdrop.InnerHighlightBrush(dark);
        DockOuterRim.BorderBrush = LiquidGlassBackdrop.OuterRimBrush(dark);
        DockDropShadow.Opacity = LiquidGlassBackdrop.ShadowOpacity(dark);
        if (!allowGlass)
        {
            DockBackdropBlurImage.Source = null;
            _hasBackdropStrip = false;
        }

        var iconTint = UiHelpers.FrozenBrush(dark
            ? Color.FromArgb(0xCC, 0xFF, 0xFF, 0xFF)
            : Color.FromRgb(0x26, 0x26, 0x26));
        SearchToggleIcon.IconBrush = iconTint;
        CreateGroupIcon.IconBrush = iconTint;

        SearchCapsule.Background = UiHelpers.FrozenBrush(dark
            ? Color.FromArgb(0xB8, 0x2B, 0x2C, 0x31)
            : Color.FromArgb(0xCC, 0xFF, 0xFF, 0xFF));
        SearchCapsule.BorderBrush = UiHelpers.FrozenBrush(dark
            ? Color.FromArgb(0x28, 0xFF, 0xFF, 0xFF)
            : Color.FromArgb(0x20, 0x00, 0x00, 0x00));
        SearchBox.Foreground = primaryText;
        SearchBox.CaretBrush = primaryText;
        EmptyStateText.Foreground = primaryText;
        EmptyStateIcon.IconBrush = primaryText;

        Resources["DockMenuBg"] = UiHelpers.FrozenBrush(dark ? Color.FromArgb(0xFA, 0x24, 0x25, 0x29) : Color.FromArgb(0xFA, 0xFF, 0xFF, 0xFF));
        Resources["DockMenuBorder"] = UiHelpers.FrozenBrush(dark ? Color.FromArgb(0x28, 0xFF, 0xFF, 0xFF) : Color.FromArgb(0x1F, 0x00, 0x00, 0x00));
        Resources["DockMenuFg"] = primaryText;
        Resources["DockMenuHover"] = UiHelpers.FrozenBrush(dark ? Color.FromArgb(0x2E, 0x0A, 0x84, 0xFF) : Color.FromArgb(0x18, 0x00, 0x7A, 0xFF));
        Resources["DockMenuSep"] = UiHelpers.FrozenBrush(dark ? Color.FromArgb(0x1E, 0xFF, 0xFF, 0xFF) : Color.FromArgb(0x14, 0x00, 0x00, 0x00));
    }

    internal bool SelectItemBySyncKey(string syncKey)
    {
        var match = _items.FirstOrDefault(i => string.Equals(i.Row.SyncKey, syncKey, StringComparison.Ordinal));
        if (match is null) return false;
        CardList.SelectedItem = match;
        CardList.ScrollIntoView(match);
        return true;
    }

    public void ApplySettings(RuntimeSettings settings)
    {
        _settings = settings;
        _sort = settings.DefaultSort;
        ShowInTaskbar = settings.ShowTaskbarIcon;
        _shortcuts?.Configure(settings);
        UpdateSyncToolbarIcons();
        UpdateActiveFilterChip();
        ScheduleReload();
    }

    public void ScheduleReload(bool refreshFilters = true) => _ = ReloadAsync(refreshFilters);

    /// <summary>高频进度回调原地刷新命中卡片的进度条与速率，零 SQLite 重查且不重建 WPF 视觉树。</summary>
    public void UpdateCardTransferProgress(string syncKey)
    {
        if (!IsVisible || _items.Count == 0) return;
        var transfer = AppHost.ActiveTransferFor(syncKey);
        foreach (var card in _items)
        {
            if (string.Equals(card.Row.SyncKey, syncKey, StringComparison.Ordinal))
                card.ApplyLiveTransfer(transfer, notify: true);
        }
    }

    public void ToggleVisibility()
    {
        if (IsVisible) { HideDock(); return; }
        ShowDock();
        if (_settings.FocusSearchOnOpen) OpenSearchAndFocus();
    }

    public void ShowDock()
    {
        var shouldResetScroll = false;
        if (!IsVisible)
        {
            ApplyOpenSelectionDefaults();
            shouldResetScroll = _settings.ScrollToTopOnOpen;
            CaptureReturnForeground();
            PositionWindow();
            EnsureDockGlassClip();
            CaptureDockBackdrop();
            Show();
            SyncDockKeyboardMode();
            InstallOutsideClickHook();
        }
        _ = ReloadAndOptionallyScrollTopAsync(shouldResetScroll, immediate: true);
    }

    private void EnsureDockGlassClip()
    {
        var w = Math.Max(100, Width - ShadowPadX * 2);
        var h = Math.Max(100, Height - ShadowPadTop - ShadowPadBottom);
        var clip = new RectangleGeometry(new Rect(0, 0, w, h), DockCornerRadius, DockCornerRadius);
        clip.Freeze();
        DockGlassClipHost.Clip = clip;
    }

    internal void SyncDockKeyboardMode()
    {
        if (_shortcuts is null) return;
        if (!IsVisible)
        {
            _shortcuts.SetDockKeyboardMode(DockKeyboardMode.Inactive);
            return;
        }
        if (_editing || _activePopover is { IsVisible: true } || _previewWindow is { IsVisible: true, IsInteractive: true })
        {
            _shortcuts.SetDockKeyboardMode(DockKeyboardMode.Editing);
            return;
        }
        _shortcuts.SetDockKeyboardMode(DockKeyboardMode.Navigation);
    }

    private void ApplyOpenSelectionDefaults()
    {
        if (_settings.SelectRangeOnOpen == "favorite")
        {
            _scope = "收藏";
            _groupId = null;
        }
        else
        {
            if (_settings.SelectRangeOnOpen == "all" && _scope == "收藏")
                _scope = "全部";

            if (_settings.SelectCategoryOnOpen is "全部" or "文本" or "图片" or "文件")
                _scope = _settings.SelectCategoryOnOpen;
            else if (_settings.SelectCategoryOnOpen == "all")
                _scope = "全部";

            if (_settings.SelectGroupOnOpen == "all")
                _groupId = null;
            else if (!string.IsNullOrWhiteSpace(_settings.SelectGroupOnOpen)
                && _settings.SelectGroupOnOpen != "preserve")
            {
                _groupId = _settings.SelectGroupOnOpen;
                if (_scope == "收藏") _scope = "全部";
            }
        }
        UpdateScopePills();
        UpdateActiveFilterChip();
    }

    private async Task ReloadAndOptionallyScrollTopAsync(bool scrollToTop, bool immediate = false)
    {
        await ReloadAsync(refreshFilters: true, immediate: immediate);
        if (!scrollToTop || !IsVisible) return;
        if (_items.Count > 0) SelectById(_items[0].Id);
        var scroller = FindDescendant<ScrollViewer>(CardList);
        scroller?.ScrollToHorizontalOffset(0);
    }

    public async Task ReloadAsync(bool refreshFilters = true, bool immediate = false)
    {
        _reloadCancellation?.Cancel();
        _reloadCancellation?.Dispose();
        _reloadCancellation = new CancellationTokenSource();
        var cancellation = _reloadCancellation.Token;
        try
        {
            if (!immediate) await Task.Delay(50, cancellation);
            var queryText = EffectiveSearchText();
            var onlinePeers = AppHost.OnlinePeerIds;
            var rows = await _uiStore.QueryCardsAsync(
                new UiQuery(queryText, _scope, _sourceAppId, _groupId, _sort),
                onlinePeers,
                cancellation);
            var selectedId = Selected?.Id;
            ReconcileItems(rows, queryText, onlinePeers.Count > 0);
            SelectById(selectedId ?? _items.FirstOrDefault()?.Id);
            UpdateEmptyState(queryText);
            UpdateActiveFilterChip();
            if (refreshFilters) await ReloadFiltersAsync();
        }
        catch (OperationCanceledException) when (cancellation.IsCancellationRequested) { }
    }

    private void UpdateEmptyState(string queryText)
    {
        if (_items.Count > 0)
        {
            EmptyStatePanel.Visibility = Visibility.Collapsed;
            return;
        }
        EmptyStateText.Text = string.IsNullOrWhiteSpace(queryText)
            ? "暂无剪贴板记录，复制任意内容即可自动收录"
            : $"没有找到匹配「{queryText}」的记录";
        EmptyStatePanel.Visibility = Visibility.Visible;
    }

    private void UpdateActiveFilterChip()
    {
        var parts = new List<string>();
        if (_groupId is null && _scope is "文本" or "图片" or "文件")
            parts.Add(_scope);
        if (_sourceAppId is not null)
        {
            var app = _sources.FirstOrDefault(s => s.Id == _sourceAppId);
            if (app is not null) parts.Add(app.Name);
        }
        if (!string.Equals(_sort, _settings.DefaultSort, StringComparison.Ordinal))
            parts.Add(_sort);

        if (parts.Count == 0)
        {
            ActiveFilterChip.Visibility = Visibility.Collapsed;
            return;
        }
        ActiveFilterChipText.Text = string.Join(" · ", parts);
        ActiveFilterChip.Visibility = Visibility.Visible;
    }

    /// 增量同步 ObservableCollection：复用未变化卡片实例与 WPF 容器，消除全量 Clear 带来的闪动与重复解码。
    private void ReconcileItems(IReadOnlyList<ClipboardCardRow> rows, string queryText, bool hasOnlineLan)
    {
        if (rows.Count == 0)
        {
            if (_items.Count > 0) _items.Clear();
            return;
        }
        var isDark = WindowMaterialService.IsDarkMode();
        var localDeviceId = AppHost.Identity?.DeviceId ?? string.Empty;
        var targetIds = new HashSet<string>(rows.Count, StringComparer.Ordinal);
        foreach (var r in rows) targetIds.Add(r.Id);

        for (var i = _items.Count - 1; i >= 0; i--)
        {
            if (!targetIds.Contains(_items[i].Id)) _items.RemoveAt(i);
        }

        for (var targetIdx = 0; targetIdx < rows.Count; targetIdx++)
        {
            var row = rows[targetIdx];
            var transfer = AppHost.ActiveTransferFor(row.SyncKey);
            var existingIdx = -1;
            for (var j = targetIdx; j < _items.Count; j++)
            {
                if (string.Equals(_items[j].Id, row.Id, StringComparison.Ordinal))
                {
                    existingIdx = j;
                    break;
                }
            }
            if (existingIdx >= 0)
            {
                if (existingIdx != targetIdx) _items.Move(existingIdx, targetIdx);
                var existing = _items[targetIdx];
                if (existing.MatchesSnapshot(row, _settings, queryText, hasOnlineLan, isDark))
                {
                    existing.Index = targetIdx;
                    existing.ApplyLiveTransfer(transfer, notify: true);
                }
                else
                {
                    var created = new ClipboardCardModel(row, _settings, _dataRoot, queryText, hasOnlineLan, transfer, localDeviceId, isDark, targetIdx)
                    {
                        IsSelected = existing.IsSelected
                    };
                    created.SetCopiedFeedback(string.Equals(row.Id, _copiedFeedbackItemId, StringComparison.Ordinal));
                    created.SetCtrlLinkActive(_ctrlPressed);
                    _items[targetIdx] = created;
                }
            }
            else
            {
                var created = new ClipboardCardModel(row, _settings, _dataRoot, queryText, hasOnlineLan, transfer, localDeviceId, isDark, targetIdx);
                created.SetCopiedFeedback(string.Equals(row.Id, _copiedFeedbackItemId, StringComparison.Ordinal));
                created.SetCtrlLinkActive(_ctrlPressed);
                _items.Insert(targetIdx, created);
            }
        }
    }

    private async Task ReloadFiltersAsync()
    {
        var dark = WindowMaterialService.IsDarkMode();
        _sources = await _uiStore.GetSourceApplicationsAsync();
        _groups = await _uiStore.GetGroupsAsync();
        GroupTabs.ItemsSource = _groups
            .Where(g => !g.IsHidden)
            .Select(g => new GroupTabModel(g.Id, g.Name, g.Icon, _groupId == g.Id, dark))
            .ToArray();
        UpdateActiveFilterChip();
    }

    private void UpdateScopePills()
    {
        var dark = WindowMaterialService.IsDarkMode();
        var activeBg = UiHelpers.FrozenBrush(dark
            ? Color.FromArgb(0x33, 0xFF, 0xFF, 0xFF)
            : Color.FromRgb(0xE5, 0xE7, 0xEB));
        var activeFg = UiHelpers.FrozenBrush(dark
            ? Color.FromRgb(0xFF, 0xFF, 0xFF)
            : Color.FromRgb(0x11, 0x18, 0x27));
        var normalFg = UiHelpers.FrozenBrush(dark
            ? Color.FromArgb(0xD1, 0xFF, 0xFF, 0xFF)
            : Color.FromRgb(0x40, 0x40, 0x40));

        var isAllActive = _groupId is null && _scope != "收藏";
        ScopeAllBtn.Background = isAllActive ? activeBg : Brushes.Transparent;
        ScopeAllBtn.Foreground = isAllActive ? activeFg : normalFg;
        ScopeAllIcon.IconBrush = UiHelpers.FrozenBrush(isAllActive
            ? (dark ? Color.FromArgb(0xCC, 0xFF, 0xFF, 0xFF) : Color.FromRgb(0x4B, 0x55, 0x63))
            : (dark ? Color.FromArgb(0x99, 0xFF, 0xFF, 0xFF) : Color.FromRgb(0xA3, 0xA3, 0xA3)));

        var isFavActive = _groupId is null && _scope == "收藏";
        ScopeFavBtn.Background = isFavActive ? activeBg : Brushes.Transparent;
        ScopeFavBtn.Foreground = isFavActive ? activeFg : normalFg;
        ScopeFavIcon.Filled = isFavActive;
        ScopeFavIcon.IconBrush = UiHelpers.FrozenBrush(isFavActive
            ? Color.FromRgb(0xF5, 0x9E, 0x0B)
            : (dark ? Color.FromArgb(0x99, 0xFF, 0xFF, 0xFF) : Color.FromRgb(0xA3, 0xA3, 0xA3)));

        if (_groups.Count > 0)
        {
            GroupTabs.ItemsSource = _groups
                .Where(g => !g.IsHidden)
                .Select(g => new GroupTabModel(g.Id, g.Name, g.Icon, _groupId == g.Id, dark))
                .ToArray();
        }
    }

    private void CardStrip_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        // 1:1 对齐 macOS / EcoPaste 正方形大卡片比例：卡片宽高随底栏高度等比舒展
        var h = Math.Max(186, e.NewSize.Height - 4);
        var w = Math.Max(184, h - 2);
        CardShellHeight = h;
        CardShellWidth = w;
    }

    private void OnSourceInitialized(object? sender, EventArgs e)
    {
        var hwnd = new WindowInteropHelper(this).Handle;
        _dockHwnd = hwnd;
        SetNoActivate(hwnd, true);
        ApplyChromeTheme();

        Win32Native.RegisterClipboardFormat(ClipboardCaptureService.OriginFormat);
        Win32Native.AddClipboardFormatListener(hwnd);
        HwndSource.FromHwnd(hwnd)?.AddHook(WndProc);
        SystemEvents.UserPreferenceChanged += OnUserPreferenceChanged;
        _shortcuts = new GlobalShortcutService(
            this,
            ToggleVisibility,
            AppHost.ShowSettings,
            HandleHookNavigationKey,
            BeginSearchHandoff,
            down => RunOnUi(() => UpdateCtrlLinkState(down)));
        _shortcuts.Configure(_settings);
        PositionWindow();
    }

    private void OnClosed(object? sender, EventArgs e)
    {
        UninstallOutsideClickHook();
        CloseActivePopover();
        CloseHoverPreview();

        AppHost.SyncStatusUpdated -= OnSyncStatusUpdated;
        AppHost.TransfersUpdated -= OnSyncStatusUpdated;
        AppHost.UpdateStateChanged -= OnUpdateStateChanged;
        _copiedFeedbackTimer?.Stop();
        TextCompositionManager.RemovePreviewTextInputStartHandler(SearchBox, SearchBox_PreviewTextInputUpdate);
        TextCompositionManager.RemovePreviewTextInputUpdateHandler(SearchBox, SearchBox_PreviewTextInputUpdate);
        TextCompositionManager.RemovePreviewTextInputHandler(SearchBox, SearchBox_PreviewTextInputCommit);
        SystemEvents.UserPreferenceChanged -= OnUserPreferenceChanged;
        _shortcuts?.Dispose();
        var hwnd = new WindowInteropHelper(this).Handle;
        if (hwnd != IntPtr.Zero) Win32Native.RemoveClipboardFormatListener(hwnd);
        _reloadCancellation?.Cancel();
        _reloadCancellation?.Dispose();
    }

    private void OnUserPreferenceChanged(object? sender, UserPreferenceChangedEventArgs e)
    {
        if (e.Category is UserPreferenceCategory.General or UserPreferenceCategory.Color or UserPreferenceCategory.VisualStyle)
            Dispatcher.BeginInvoke(RefreshBackdropAndTheme);
    }

    private void RefreshBackdropAndTheme()
    {
        ApplyChromeTheme();
        UpdateScopePills();
        UpdateSyncToolbarIcons();
        ScheduleReload(refreshFilters: false);
    }

    private IntPtr WndProc(IntPtr hwnd, int message, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        if (message == Win32Native.WM_CLIPBOARDUPDATE)
            _capture.NotifyClipboardChanged(Win32Native.GetClipboardSequenceNumber());
        if (message == Win32Native.WM_SETTINGCHANGE)
            Dispatcher.BeginInvoke(RefreshBackdropAndTheme);
        if (message is Win32Native.WM_SYSKEYDOWN or Win32Native.WM_SYSKEYUP)
            handled = true;
        if (message == Win32Native.WM_MOUSEHWHEEL)
        {
            var delta = unchecked((short)((wParam.ToInt64() >> 16) & 0xFFFF));
            if (delta != 0)
            {
                ScrollCardStripBy(delta * 0.85);
                handled = true;
            }
        }
        return IntPtr.Zero;
    }

    private void InstallOutsideClickHook()
    {
        if (!IsVisible || _mouseHook != IntPtr.Zero) return;
        _mouseProc ??= MouseHookCallback;
        _mouseHook = Win32Native.SetWindowsHookEx(Win32Native.WH_MOUSE_LL, _mouseProc, IntPtr.Zero, 0);
    }

    private void UninstallOutsideClickHook()
    {
        if (_mouseHook == IntPtr.Zero) return;
        Win32Native.UnhookWindowsHookEx(_mouseHook);
        _mouseHook = IntPtr.Zero;
    }

    private IntPtr MouseHookCallback(int code, IntPtr wParam, IntPtr lParam)
    {
        if (code >= 0)
        {
            var msg = wParam.ToInt32();
            if (msg is Win32Native.WM_MOUSEWHEEL or Win32Native.WM_MOUSEHWHEEL)
            {
                var info = Marshal.PtrToStructure<Win32Native.MSLLHOOKSTRUCT>(lParam);
                if (_dockHwnd != IntPtr.Zero && Win32Native.WindowFromPoint(info.Pt) == _dockHwnd)
                {
                    var delta = unchecked((short)((info.MouseData >> 16) & 0xFFFF));
                    if (delta != 0)
                    {
                        var offsetDelta = msg == Win32Native.WM_MOUSEHWHEEL ? delta * 0.85 : -delta * 0.9;
                        Dispatcher.BeginInvoke(() => ScrollCardStripBy(offsetDelta), DispatcherPriority.Send);
                        return (IntPtr)1;
                    }
                }
            }
            else if (!_isPinned && msg is Win32Native.WM_LBUTTONDOWN or Win32Native.WM_RBUTTONDOWN or Win32Native.WM_MBUTTONDOWN)
            {
                var pt = Marshal.PtrToStructure<Win32Native.MSLLHOOKSTRUCT>(lParam).Pt;
                if (_dockHwnd == IntPtr.Zero || !Win32Native.GetWindowRect(_dockHwnd, out var rect) || !IsInsideVisibleDock(rect, pt.X, pt.Y))
                    Dispatcher.BeginInvoke(() => CheckOutsideClickAndHide(pt), DispatcherPriority.Send);
            }
        }
        return Win32Native.CallNextHookEx(_mouseHook, code, wParam, lParam);
    }

    private void CheckOutsideClickAndHide(Win32Native.POINT pt)
    {
        if (!IsVisible || _isPinned) return;

        var dockHwnd = _dockHwnd != IntPtr.Zero ? _dockHwnd : new WindowInteropHelper(this).Handle;
        if (dockHwnd != IntPtr.Zero && Win32Native.GetWindowRect(dockHwnd, out var dockRect) && IsInsideVisibleDock(dockRect, pt.X, pt.Y))
            return;

        if (_previewWindow is { IsVisible: true } && _previewWindow.ContainsScreenPoint(pt.X, pt.Y))
            return;

        if (_activePopover is { IsVisible: true } && _activePopover.ContainsScreenPoint(pt.X, pt.Y))
            return;

        foreach (Window owned in OwnedWindows)
        {
            if (owned.IsVisible && owned != _previewWindow && owned != _activePopover) return;
        }

        foreach (PresentationSource source in PresentationSource.CurrentSources)
        {
            if (source is HwndSource hs && hs.RootVisual is FrameworkElement fe
                && fe.GetType().Name.Contains("PopupRoot", StringComparison.Ordinal)
                && hs.Handle != IntPtr.Zero
                && Win32Native.GetWindowRect(hs.Handle, out var popupRect)
                && popupRect.Contains(pt.X, pt.Y))
            {
                return;
            }
        }

        HideDock();
    }

    private bool IsInsideVisibleDock(Win32Native.RECT rect, int x, int y)
    {
        var padX = (int)Math.Round(ShadowPadX * _lastDpiScaleX);
        var padTop = (int)Math.Round(ShadowPadTop * _lastDpiScaleY);
        var padBottom = (int)Math.Round(ShadowPadBottom * _lastDpiScaleY);
        return x >= rect.Left + padX && x <= rect.Right - padX
            && y >= rect.Top + padTop && y <= rect.Bottom - padBottom;
    }

    private void DockGlassFrame_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        if (e.NewSize.Width <= 0 || e.NewSize.Height <= 0) return;
        var clip = new RectangleGeometry(new Rect(0, 0, e.NewSize.Width, e.NewSize.Height), DockCornerRadius, DockCornerRadius);
        clip.Freeze();
        DockGlassClipHost.Clip = clip;
        UpdateBackdropOffsetForResize();
    }

    private void UpdateBackdropOffsetForResize()
    {
        if (!_hasBackdropStrip) return;
        Canvas.SetTop(DockBackdropBlurImage, _capturedStripTop - (Top + ShadowPadTop));
    }

    private (double sx, double sy) GetEffectiveDpiScale()
    {
        if (_dockHwnd != IntPtr.Zero)
        {
            var dpi = VisualTreeHelper.GetDpi(this);
            if (dpi.DpiScaleX > 0 && dpi.DpiScaleY > 0)
            {
                _lastDpiScaleX = dpi.DpiScaleX;
                _lastDpiScaleY = dpi.DpiScaleY;
                return (dpi.DpiScaleX, dpi.DpiScaleY);
            }
        }
        try
        {
            using var g = System.Drawing.Graphics.FromHwnd(IntPtr.Zero);
            _lastDpiScaleX = g.DpiX / 96.0;
            _lastDpiScaleY = g.DpiY / 96.0;
            return (_lastDpiScaleX, _lastDpiScaleY);
        }
        catch
        {
            return (1.0, 1.0);
        }
    }

    /// <summary>唤出前采样屏幕底部可拉伸带位图，供 22px 矢量大圆角 GPU 高斯模糊与拖拽调高无缝复用。</summary>
    private void CaptureDockBackdrop()
    {
        if (!WindowMaterialService.IsTransparencyAllowed())
        {
            DockBackdropBlurImage.Source = null;
            _hasBackdropStrip = false;
            return;
        }
        var (sx, sy) = GetEffectiveDpiScale();
        var screenBounds = GetTargetMonitorBounds();
        var visualLeft = Left + ShadowPadX;
        var visualTop = Top + ShadowPadTop;
        var visualW = Math.Max(100, Width - ShadowPadX * 2);
        var visualH = Math.Max(100, Height - ShadowPadTop - ShadowPadBottom);
        var visualBottom = visualTop + visualH;

        var stripLeft = visualLeft - BackdropBleed;
        var stripTop = Math.Max(screenBounds.Top, visualBottom - MaxVisualHeight - BackdropBleed);
        var stripW = visualW + BackdropBleed * 2;
        var stripH = Math.Max(visualH + BackdropBleed * 2, visualBottom + BackdropBleed - stripTop);

        var bmp = LiquidGlassBackdrop.CaptureScreenRegion(stripLeft, stripTop, stripW, stripH, sx, sy);
        DockBackdropBlurImage.Source = bmp;
        if (bmp is null)
        {
            _hasBackdropStrip = false;
            return;
        }
        _capturedStripTop = stripTop;
        _hasBackdropStrip = true;
        DockBackdropBlurImage.Width = stripW;
        DockBackdropBlurImage.Height = stripH;
        Canvas.SetLeft(DockBackdropBlurImage, -BackdropBleed);
        Canvas.SetTop(DockBackdropBlurImage, stripTop - visualTop);
    }

    private void PositionWindow()
    {
        var screenBounds = GetTargetMonitorBounds();
        var visualWidth = Math.Max(680, screenBounds.Width - ShadowPadX * 2);
        if (_settings.WindowPosition == "屏幕居中")
        {
            Width = Math.Min(Math.Max(900, screenBounds.Width - 120), visualWidth) + ShadowPadX * 2;
            Left = screenBounds.Left + (screenBounds.Width - Width) / 2;
            Top = screenBounds.Top + (screenBounds.Height - Height) / 2;
        }
        else if (_settings.WindowPosition != "记住上次位置")
        {
            // 1:1 对齐 macOS Liquid Glass：左右各留 14px、底部浮起 10px，呈现完整四角 22px 悬浮大圆角底栏
            Width = visualWidth + ShadowPadX * 2;
            Left = screenBounds.Left;
            Top = screenBounds.Bottom - Height;
        }
    }

    internal Rect GetTargetMonitorBounds()
    {
        var (sx, sy) = GetEffectiveDpiScale();

        System.Windows.Forms.Screen? screen = null;
        if (_settings.WindowPosition == "跟随鼠标" && Win32Native.GetCursorPos(out var pt))
            screen = System.Windows.Forms.Screen.FromPoint(new System.Drawing.Point(pt.X, pt.Y));
        screen ??= System.Windows.Forms.Screen.PrimaryScreen;

        if (screen is not null)
        {
            var b = screen.Bounds;
            return new Rect(b.Left / sx, b.Top / sy, b.Width / sx, b.Height / sy);
        }
        return new Rect(0, 0, SystemParameters.PrimaryScreenWidth, SystemParameters.PrimaryScreenHeight);
    }

    private void CaptureReturnForeground()
    {
        var self = new WindowInteropHelper(this).Handle;
        var foreground = Win32Native.GetForegroundWindow();
        _returnForeground = foreground != IntPtr.Zero && foreground != self ? foreground : IntPtr.Zero;
    }

    private void SetSearchOpen(bool open)
    {
        _searchOpen = open;
        HeaderTabsPanel.Visibility = open ? Visibility.Collapsed : Visibility.Visible;
        SearchBarPanel.Visibility = open ? Visibility.Visible : Visibility.Collapsed;
    }

    private void OpenSearchAndFocus(string? initialText = null)
    {
        CloseActivePopover();
        SetSearchOpen(true);
        if (!string.IsNullOrEmpty(initialText))
        {
            SearchBox.Text = (SearchBox.Text ?? string.Empty) + initialText;
            SearchBox.CaretIndex = SearchBox.Text.Length;
        }
        BeginEditing(SearchBox);
    }

    private void ShowCopiedFeedback(string itemId)
    {
        _copiedFeedbackItemId = itemId;
        foreach (var card in _items)
            card.SetCopiedFeedback(string.Equals(card.Id, itemId, StringComparison.Ordinal));

        _copiedFeedbackTimer?.Stop();
        _copiedFeedbackTimer ??= new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(1200) };
        _copiedFeedbackTimer.Tick -= OnCopiedFeedbackTimerTick;
        _copiedFeedbackTimer.Tick += OnCopiedFeedbackTimerTick;
        _copiedFeedbackTimer.Start();
    }

    private void OnCopiedFeedbackTimerTick(object? sender, EventArgs e)
    {
        _copiedFeedbackTimer?.Stop();
        _copiedFeedbackItemId = null;
        foreach (var card in _items) card.SetCopiedFeedback(false);
    }

    private void UpdateCtrlLinkState(bool ctrlDown)
    {
        if (_ctrlPressed == ctrlDown) return;
        _ctrlPressed = ctrlDown;
        foreach (var card in _items) card.SetCtrlLinkActive(ctrlDown);
    }

    private void BeginSearchHandoff(long sessionId)
    {
        if (!IsVisible || _activePopover is { IsVisible: true })
        {
            _shortcuts?.CancelSearchHandoff(sessionId, IsVisible ? DockKeyboardMode.Navigation : DockKeyboardMode.Inactive);
            return;
        }
        CloseHoverPreview();
        SetSearchOpen(true);
        BeginEditing(SearchBox, skipModeSync: true);
        _ = ConfirmSearchHandoffWhenFocusedAsync(sessionId);
    }

    private async Task ConfirmSearchHandoffWhenFocusedAsync(long sessionId)
    {
        var self = _dockHwnd != IntPtr.Zero ? _dockHwnd : new WindowInteropHelper(this).Handle;
        for (var attempt = 0; attempt < 8; attempt++)
        {
            if (!IsVisible || !_searchOpen)
            {
                _shortcuts?.CancelSearchHandoff(sessionId, IsVisible ? DockKeyboardMode.Navigation : DockKeyboardMode.Inactive);
                return;
            }
            if (SearchBox.IsKeyboardFocusWithin && Win32Native.GetForegroundWindow() == self)
            {
                _shortcuts?.ConfirmSearchHandoff(sessionId);
                return;
            }
            SearchBox.Focus();
            Keyboard.Focus(SearchBox);
            await Task.Delay(15);
        }
        _shortcuts?.CancelSearchHandoff(sessionId, IsVisible ? DockKeyboardMode.Editing : DockKeyboardMode.Inactive);
        SyncDockKeyboardMode();
    }

    private void BeginEditing(Control target, bool skipModeSync = false)
    {
        if (!_editing)
        {
            var self = new WindowInteropHelper(this).Handle;
            var foreground = Win32Native.GetForegroundWindow();
            if (foreground != IntPtr.Zero && foreground != self) _returnForeground = foreground;
            SetNoActivate(self, false);
            Win32Native.SetForegroundWindow(self);
            Activate();
            _editing = true;
            if (!skipModeSync) SyncDockKeyboardMode();
        }
        Dispatcher.BeginInvoke(() =>
        {
            target.Focus();
            Keyboard.Focus(target);
            if (target is TextBox tb) tb.CaretIndex = tb.Text.Length;
        }, DispatcherPriority.Input);
    }

    private void EndEditing(bool restoreForeground)
    {
        _imeCompositionText = string.Empty;
        if (!_editing)
        {
            SyncDockKeyboardMode();
            return;
        }
        Keyboard.ClearFocus();
        SetNoActivate(new WindowInteropHelper(this).Handle, true);
        _editing = false;
        if (restoreForeground && _returnForeground != IntPtr.Zero)
            Win32Native.SetForegroundWindow(_returnForeground);
        SyncDockKeyboardMode();
    }

    private static void SetNoActivate(IntPtr hwnd, bool enabled)
    {
        var style = Win32Native.GetWindowLong(hwnd, Win32Native.GWL_EXSTYLE) | Win32Native.WS_EX_TOOLWINDOW;
        style = enabled ? style | Win32Native.WS_EX_NOACTIVATE : style & ~Win32Native.WS_EX_NOACTIVATE;
        Win32Native.SetWindowLong(hwnd, Win32Native.GWL_EXSTYLE, style);
        Win32Native.SetWindowPos(
            hwnd, IntPtr.Zero, 0, 0, 0, 0,
            Win32Native.SWP_NOMOVE | Win32Native.SWP_NOSIZE | Win32Native.SWP_NOZORDER
            | Win32Native.SWP_NOACTIVATE | Win32Native.SWP_FRAMECHANGED);
    }

    private void HideDock()
    {
        _shortcuts?.SetDockKeyboardMode(DockKeyboardMode.Inactive);
        UninstallOutsideClickHook();
        CloseActivePopover();
        CloseHoverPreview();
        UpdateCtrlLinkState(false);
        Hide();
        // 收起时主动释放桌面采样位图与 GPU 纹理缓存，避免后台常驻占用内存
        DockBackdropBlurImage.Source = null;
        _hasBackdropStrip = false;
        EndEditing(true);
        if (_settings.ClearSearchOnHide)
        {
            SearchBox.Clear();
            SetSearchOpen(false);
        }
    }

    private ClipboardCardModel? Selected => _items.FirstOrDefault(item => item.IsSelected);

    private void SelectById(string? id)
    {
        foreach (var item in _items) item.IsSelected = item.Id == id;
    }
}
