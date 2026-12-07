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
    private DockGlassPopupWindow? _hoverPreviewPopup;
    private DockGlassPopupWindow? _activePopover;
    private string? _activePopoverKey;
    private CompositionGlassHost? _glassHost;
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
        Height = Math.Clamp(settings.DockHeight, MinHeight, MaxHeight);
        ShowInTaskbar = settings.ShowTaskbarIcon;
        SourceInitialized += OnSourceInitialized;
        Closed += OnClosed;
        Loaded += async (_, _) =>
        {
            AppHost.SyncStatusUpdated += OnSyncStatusUpdated;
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

        var lanEnabled = _settings.LanEnabled;
        var hasLanOnline = lanEnabled && AppHost.OnlinePeerCount > 0;
        LanStatusIcon.Glyph = lanEnabled ? "Wifi" : "WifiOff";
        LanStatusIcon.IconBrush = hasLanOnline
            ? UiHelpers.FrozenBrush(Color.FromRgb(0x22, 0xC5, 0x5E))
            : mutedBrush;

        var cloudConfigured = _settings.HubEnabled && !string.IsNullOrWhiteSpace(_settings.HubUrl);
        CloudStatusIcon.Glyph = cloudConfigured ? "Cloud" : "CloudOff";
        CloudStatusIcon.IconBrush = !cloudConfigured
            ? mutedBrush
            : AppHost.HubConnectionState switch
            {
                HubConnectionState.Connected => UiHelpers.FrozenBrush(Color.FromRgb(0x22, 0xC5, 0x5E)),
                HubConnectionState.Connecting => UiHelpers.FrozenBrush(Color.FromRgb(0x16, 0x77, 0xFF)),
                _ => UiHelpers.FrozenBrush(Color.FromRgb(0xF5, 0x9E, 0x0B)),
            };

        TransfersIcon.IconBrush = mutedBrush;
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
        var primaryText = UiHelpers.FrozenBrush(dark ? Color.FromRgb(0xF5, 0xF5, 0xF5) : Color.FromRgb(0x17, 0x17, 0x17));
        Foreground = primaryText;

        RootSurface.BorderBrush = UiHelpers.FrozenBrush(dark
            ? Color.FromArgb(0x26, 0xFF, 0xFF, 0xFF)
            : Color.FromArgb(0x88, 0xFF, 0xFF, 0xFF));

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

        _glassHost?.RefreshTheme();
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
        if (!IsVisible)
        {
            CaptureReturnForeground();
            PositionWindow();
            Show();
            _glassHost?.SyncGeometryAndZOrder();
            InstallOutsideClickHook();
        }
        ScheduleReload();
    }

    public async Task ReloadAsync(bool refreshFilters = true)
    {
        _reloadCancellation?.Cancel();
        _reloadCancellation?.Dispose();
        _reloadCancellation = new CancellationTokenSource();
        var cancellation = _reloadCancellation.Token;
        try
        {
            await Task.Delay(50, cancellation);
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
                    _items[targetIdx] = new ClipboardCardModel(row, _settings, _dataRoot, queryText, hasOnlineLan, transfer, localDeviceId, isDark, targetIdx)
                    {
                        IsSelected = existing.IsSelected
                    };
                }
            }
            else
            {
                _items.Insert(targetIdx, new ClipboardCardModel(row, _settings, _dataRoot, queryText, hasOnlineLan, transfer, localDeviceId, isDark, targetIdx));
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

        _glassHost = new CompositionGlassHost(this, cornerRadius: 26, enableShadow: true, shadowInsetX: 24, shadowInsetTop: 18, shadowInsetBottom: 14);
        _glassHost.Attach();
        ApplyChromeTheme();

        Win32Native.RegisterClipboardFormat(ClipboardCaptureService.OriginFormat);
        Win32Native.AddClipboardFormatListener(hwnd);
        HwndSource.FromHwnd(hwnd)?.AddHook(WndProc);
        SystemEvents.UserPreferenceChanged += OnUserPreferenceChanged;
        _shortcuts = new GlobalShortcutService(this, ToggleVisibility, AppHost.ShowSettings);
        _shortcuts.Configure(_settings);
        PositionWindow();
    }

    private void OnClosed(object? sender, EventArgs e)
    {
        UninstallOutsideClickHook();
        CloseActivePopover();
        CloseHoverPreview();
        _glassHost?.Dispose();
        _glassHost = null;

        AppHost.SyncStatusUpdated -= OnSyncStatusUpdated;
        AppHost.UpdateStateChanged -= OnUpdateStateChanged;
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
        return IntPtr.Zero;
    }

    private void InstallOutsideClickHook()
    {
        if (_isPinned || !IsVisible || _mouseHook != IntPtr.Zero) return;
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
        if (code >= 0 && !_isPinned)
        {
            var msg = wParam.ToInt32();
            if (msg is Win32Native.WM_LBUTTONDOWN or Win32Native.WM_RBUTTONDOWN or Win32Native.WM_MBUTTONDOWN)
            {
                var pt = Marshal.PtrToStructure<Win32Native.MSLLHOOKSTRUCT>(lParam).Pt;
                if (_dockHwnd == IntPtr.Zero || !Win32Native.GetWindowRect(_dockHwnd, out var rect) || !rect.Contains(pt.X, pt.Y))
                    Dispatcher.BeginInvoke(() => CheckOutsideClickAndHide(pt), DispatcherPriority.Send);
            }
        }
        return Win32Native.CallNextHookEx(_mouseHook, code, wParam, lParam);
    }

    private void CheckOutsideClickAndHide(Win32Native.POINT pt)
    {
        if (!IsVisible || _isPinned) return;

        var dockHwnd = _dockHwnd != IntPtr.Zero ? _dockHwnd : new WindowInteropHelper(this).Handle;
        if (dockHwnd != IntPtr.Zero && Win32Native.GetWindowRect(dockHwnd, out var dockRect) && dockRect.Contains(pt.X, pt.Y))
            return;

        if (_hoverPreviewPopup is { IsVisible: true } && _hoverPreviewPopup.ContainsScreenPoint(pt.X, pt.Y))
            return;

        if (_activePopover is { IsVisible: true } && _activePopover.ContainsScreenPoint(pt.X, pt.Y))
            return;

        foreach (Window owned in OwnedWindows)
        {
            if (owned.IsVisible && owned != _hoverPreviewPopup && owned != _activePopover) return;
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

    private void PositionWindow()
    {
        var screenBounds = GetTargetMonitorBounds();
        var fullWidth = Math.Max(680, screenBounds.Width - 32);
        if (_settings.WindowPosition == "屏幕居中")
        {
            Width = Math.Min(Math.Max(900, screenBounds.Width - 120), fullWidth);
            Left = screenBounds.Left + (screenBounds.Width - Width) / 2;
            Top = screenBounds.Top + (screenBounds.Height - Height) / 2;
        }
        else if (_settings.WindowPosition != "记住上次位置")
        {
            // 1:1 对齐 macOS / EcoPaste：全宽铺满屏幕底栏（左右留 16px）并直接贴底覆盖任务栏
            Width = fullWidth;
            Left = screenBounds.Left + 16;
            Top = screenBounds.Bottom - Height - 6;
        }
        _glassHost?.SyncGeometryAndZOrder();
    }

    internal Rect GetTargetMonitorBounds()
    {
        var dpi = VisualTreeHelper.GetDpi(this);
        var sx = dpi.DpiScaleX > 0 ? dpi.DpiScaleX : 1.0;
        var sy = dpi.DpiScaleY > 0 ? dpi.DpiScaleY : 1.0;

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

    private void OpenSearchAndFocus()
    {
        CloseActivePopover();
        SetSearchOpen(true);
        BeginEditing(SearchBox);
    }

    private void BeginEditing(Control target)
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
        if (!_editing) return;
        Keyboard.ClearFocus();
        SetNoActivate(new WindowInteropHelper(this).Handle, true);
        _editing = false;
        if (restoreForeground && _returnForeground != IntPtr.Zero)
            Win32Native.SetForegroundWindow(_returnForeground);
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
        UninstallOutsideClickHook();
        CloseActivePopover();
        CloseHoverPreview();
        Hide();
        _glassHost?.SyncGeometryAndZOrder();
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
