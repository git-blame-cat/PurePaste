using System.Collections.ObjectModel;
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
using SystemColors = System.Windows.SystemColors;
using PurePaste.Clipboard;
using PurePaste.Platform;
using PurePaste.Storage;
using PurePaste.Sync;

namespace PurePaste.Views;

public partial class DockWindow : Window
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
    private Window? _hoverPreviewWindow;
    private IntPtr _returnForeground;
    private IntPtr _dockHwnd;
    private IntPtr _mouseHook;
    private Win32Native.LowLevelMouseProc? _mouseProc;
    private string _scope = "全部";
    private string? _groupId;
    private string? _sourceAppId;
    private string _sort;
    private string _imeCompositionText = string.Empty;
    private bool _isPinned;
    private bool _editing;
    private bool _materialEnabled;
    private GlobalShortcutService? _shortcuts;
    private IReadOnlyList<ClipboardGroupRow> _groups = [];
    private IReadOnlyList<SourceApplicationRow> _sources = [];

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
            UpdateScopePills();
            UpdateSyncToolbarIcons();
            UpdateMoreMenuDot();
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
        var lanEnabled = _settings.LanEnabled;
        var hasLanOnline = lanEnabled && AppHost.OnlinePeerCount > 0;
        LanStatusIcon.Glyph = lanEnabled ? "Wifi" : "WifiOff";
        LanStatusIcon.IconBrush = hasLanOnline ? UiHelpers.FrozenBrush(Color.FromRgb(0x22, 0xC5, 0x5E)) : null;

        var cloudConfigured = _settings.HubEnabled && !string.IsNullOrWhiteSpace(_settings.HubUrl);
        CloudStatusIcon.Glyph = cloudConfigured ? "Cloud" : "CloudOff";
        CloudStatusIcon.IconBrush = !cloudConfigured
            ? null
            : AppHost.HubConnectionState switch
            {
                HubConnectionState.Connected => UiHelpers.FrozenBrush(Color.FromRgb(0x22, 0xC5, 0x5E)),
                HubConnectionState.Connecting => UiHelpers.FrozenBrush(Color.FromRgb(0x16, 0x77, 0xFF)),
                _ => UiHelpers.FrozenBrush(Color.FromRgb(0xF5, 0x9E, 0x0B)),
            };
    }

    public void ApplySettings(RuntimeSettings settings)
    {
        _settings = settings;
        _sort = settings.DefaultSort;
        ShowInTaskbar = settings.ShowTaskbarIcon;
        _shortcuts?.Configure(settings);
        UpdateSyncToolbarIcons();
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
            await Task.Delay(60, cancellation);
            var queryText = EffectiveSearchText();
            var onlinePeers = AppHost.OnlinePeerIds;
            var rows = await _uiStore.QueryCardsAsync(
                new UiQuery(queryText, _scope, _sourceAppId, _groupId, _sort),
                onlinePeers,
                cancellation);
            var selectedId = Selected?.Id;
            ReconcileItems(rows, queryText, onlinePeers.Count > 0);
            SelectById(selectedId ?? _items.FirstOrDefault()?.Id);
            ResultCount.Text = $"{_items.Count} 条";
            if (refreshFilters) await ReloadFiltersAsync();
        }
        catch (OperationCanceledException) when (cancellation.IsCancellationRequested) { }
    }

    /// 增量同步 ObservableCollection：复用未变化卡片实例与 WPF 容器，消除全量 Clear 带来的闪动与重复解码。
    private void ReconcileItems(IReadOnlyList<ClipboardCardRow> rows, string queryText, bool hasOnlineLan)
    {
        if (rows.Count == 0)
        {
            if (_items.Count > 0) _items.Clear();
            return;
        }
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
                if (existing.MatchesSnapshot(row, _settings, queryText, hasOnlineLan))
                {
                    existing.ApplyLiveTransfer(transfer, notify: true);
                }
                else
                {
                    _items[targetIdx] = new ClipboardCardModel(row, _settings, _dataRoot, queryText, hasOnlineLan, transfer)
                    {
                        IsSelected = existing.IsSelected
                    };
                }
            }
            else
            {
                _items.Insert(targetIdx, new ClipboardCardModel(row, _settings, _dataRoot, queryText, hasOnlineLan, transfer));
            }
        }
    }

    private async Task ReloadFiltersAsync()
    {
        _sources = await _uiStore.GetSourceApplicationsAsync();
        _groups = await _uiStore.GetGroupsAsync();
        GroupTabs.ItemsSource = _groups
            .Where(g => !g.IsHidden)
            .Select(g => new GroupTabModel(g.Id, $"{g.Icon} {g.Name}".Trim(), _groupId == g.Id))
            .ToArray();
    }

    private void UpdateScopePills()
    {
        var activeBg = UiHelpers.FrozenBrush(Color.FromRgb(0x00, 0x7A, 0xFF));
        var activeFg = Brushes.White;
        var normalFg = TryFindResource("TextFillColorPrimaryBrush") as Brush ?? SystemColors.ControlTextBrush;

        void StylePill(Button btn, string scope)
        {
            var active = _groupId is null && _scope == scope;
            btn.Background = active ? activeBg : Brushes.Transparent;
            btn.Foreground = active ? activeFg : normalFg;
            btn.FontWeight = active ? FontWeights.SemiBold : FontWeights.Normal;
        }

        StylePill(ScopeAllBtn, "全部");
        StylePill(ScopeTextBtn, "文本");
        StylePill(ScopeImageBtn, "图片");
        StylePill(ScopeFilesBtn, "文件");
        StylePill(ScopeFavBtn, "收藏");
    }

    private void OnSourceInitialized(object? sender, EventArgs e)
    {
        var hwnd = new WindowInteropHelper(this).Handle;
        _dockHwnd = hwnd;
        SetNoActivate(hwnd, true);
        _materialEnabled = WindowMaterialService.Apply(hwnd);
        ApplyMaterialBackground();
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
        AppHost.SyncStatusUpdated -= OnSyncStatusUpdated;
        AppHost.UpdateStateChanged -= OnUpdateStateChanged;
        TextCompositionManager.RemovePreviewTextInputStartHandler(SearchBox, SearchBox_PreviewTextInputUpdate);
        TextCompositionManager.RemovePreviewTextInputUpdateHandler(SearchBox, SearchBox_PreviewTextInputUpdate);
        TextCompositionManager.RemovePreviewTextInputHandler(SearchBox, SearchBox_PreviewTextInputCommit);
        SystemEvents.UserPreferenceChanged -= OnUserPreferenceChanged;
        CloseHoverPreview();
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
        var hwnd = _dockHwnd != IntPtr.Zero ? _dockHwnd : new WindowInteropHelper(this).Handle;
        if (hwnd == IntPtr.Zero) return;
        _materialEnabled = WindowMaterialService.Apply(hwnd);
        ApplyMaterialBackground();
        UpdateScopePills();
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
                // 先在钩子内快筛主窗口矩形，命中窗口内部零调度成本；落点在外部时再切回 UI 线程复核悬浮预览/菜单/子对话框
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

        if (_hoverPreviewWindow is { IsVisible: true })
        {
            var previewHwnd = new WindowInteropHelper(_hoverPreviewWindow).Handle;
            if (previewHwnd != IntPtr.Zero && Win32Native.GetWindowRect(previewHwnd, out var previewRect) && previewRect.Contains(pt.X, pt.Y))
                return;
        }

        // 若存在本窗口拥有的对话框（如备注/预览/确认框），保持可见不误隐藏
        foreach (Window owned in OwnedWindows)
        {
            if (owned.IsVisible && owned != _hoverPreviewWindow) return;
        }

        // 若点击落在当前打开的右键菜单或下拉 Popup 内，保持可见以免吞掉菜单点击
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
        var workArea = GetTargetMonitorWorkArea();
        Width = Math.Min(workArea.Width - 28, 1260);
        if (_settings.WindowPosition == "屏幕居中")
        {
            Left = workArea.Left + (workArea.Width - Width) / 2;
            Top = workArea.Top + (workArea.Height - Height) / 2;
        }
        else if (_settings.WindowPosition != "记住上次位置")
        {
            Left = workArea.Left + (workArea.Width - Width) / 2;
            Top = workArea.Bottom - Height - 12;
        }
    }

    private Rect GetTargetMonitorWorkArea()
    {
        if (_settings.WindowPosition == "跟随鼠标" && Win32Native.GetCursorPos(out var pt))
        {
            var screen = System.Windows.Forms.Screen.FromPoint(new System.Drawing.Point(pt.X, pt.Y));
            var dpi = VisualTreeHelper.GetDpi(this);
            var sx = dpi.DpiScaleX > 0 ? dpi.DpiScaleX : 1.0;
            var sy = dpi.DpiScaleY > 0 ? dpi.DpiScaleY : 1.0;
            var wa = screen.WorkingArea;
            return new Rect(wa.Left / sx, wa.Top / sy, wa.Width / sx, wa.Height / sy);
        }
        return SystemParameters.WorkArea;
    }

    private void CaptureReturnForeground()
    {
        var self = new WindowInteropHelper(this).Handle;
        var foreground = Win32Native.GetForegroundWindow();
        _returnForeground = foreground != IntPtr.Zero && foreground != self ? foreground : IntPtr.Zero;
    }

    private void ApplyMaterialBackground()
    {
        if (_materialEnabled)
        {
            Background = Brushes.Transparent;
            RootSurface.Background = UiHelpers.FrozenBrush(
                WindowMaterialService.IsDarkMode()
                    ? Color.FromArgb(0x88, 0x20, 0x20, 0x24)
                    : Color.FromArgb(0xB8, 0xF8, 0xF9, 0xFC));
            return;
        }
        SetResourceReference(BackgroundProperty, "ApplicationPageBackgroundThemeBrush");
        RootSurface.SetResourceReference(Border.BackgroundProperty, "ApplicationPageBackgroundThemeBrush");
    }

    private void OpenSearchAndFocus()
    {
        SearchCapsule.Visibility = Visibility.Visible;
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
        Dispatcher.BeginInvoke(() => { target.Focus(); Keyboard.Focus(target); }, DispatcherPriority.Input);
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
        // 0ms 隐藏：先卸载鼠标钩子并立即 Hide()，再清理悬浮预览与搜索框
        UninstallOutsideClickHook();
        Hide();
        CloseHoverPreview();
        EndEditing(true);
        if (_settings.ClearSearchOnHide)
        {
            SearchBox.Clear();
            SearchCapsule.Visibility = Visibility.Collapsed;
        }
    }

    private ClipboardCardModel? Selected => _items.FirstOrDefault(item => item.IsSelected);

    private void SelectById(string? id)
    {
        foreach (var item in _items) item.IsSelected = item.Id == id;
    }
}
