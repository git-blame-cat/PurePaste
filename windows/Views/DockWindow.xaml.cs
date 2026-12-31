using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Media.Imaging;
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
    internal const double ShadowPadX = 16;
    internal const double ShadowPadTop = 14;
    private const double DockCornerRadius = 26;
    private const double BackdropBleed = 28;
    private const double MinVisualHeight = 250;
    private const double MaxVisualHeight = 680;
    private double EffectiveShadowPadBottom => _settings.WindowPosition == "屏幕居中" ? 14 : 0;

    private sealed record BackdropCaptureResult(
        CapturedBackdropBuffer Raw,
        BitmapSource Blurred,
        double StripLeft,
        double StripTop,
        double StripWidth,
        double StripHeight,
        double VisualLeft,
        double VisualTop);

    private static readonly string[] Scopes = ["全部", "文本", "图片", "文件", "收藏"];
    private static readonly Duration CardLiftDuration = new(TimeSpan.FromMilliseconds(180));
    private static readonly CubicEase CardLiftEase = CreateCardLiftEase();
    private readonly ObservableCollection<ClipboardCardModel> _items = [];
    private readonly WindowsUiStore _uiStore;
    private readonly ClipboardCaptureService _capture;
    private readonly LocalMutationService _mutations;
    private readonly string _dataRoot;
    private RuntimeSettings _settings;
    private CancellationTokenSource? _reloadCancellation;
    private DispatcherTimer? _hiddenReloadTimer;
    private DispatcherTimer? _hoverTimer;
    private ClipboardCardModel? _hoverCard;
    private FrameworkElement? _hoverCardElement;
    private DockPreviewWindow? _previewWindow;
    private DispatcherTimer? _hoverCloseTimer;
    private DockGlassPopupWindow? _activePopover;
    private string? _activePopoverKey;
    private double _capturedStripTop;
    private double _capturedStripHeight;
    private CapturedBackdropBuffer? _capturedBackdropRaw;
    private bool _hasBackdropStrip;
    private bool _dataDirty = true;
    private int _dataDirtyVersion;
    private bool _filtersDirty = true;
    private int _blurRenderEpoch;
    private double _lastDpiScaleX = 1.0;
    private double _lastDpiScaleY = 1.0;
    private IntPtr _returnForeground;
    private IntPtr _dockHwnd;
    private string _scope = "全部";
    private string? _groupId;
    private string? _sourceAppId;
    private string _sort;
    private string _imeCompositionText = string.Empty;
    private bool _isImeComposing;
    private bool _searchOpen;
    private bool _isPinned;
    private bool _ctrlPressed;
    private bool _isDockOpen;
    private bool _hasEverShown;
    private bool _isWarmingUp;
    private bool _isRevealing;
    private bool _isPasting;
    private int _showEpoch;
    private string? _copiedFeedbackItemId;
    private DispatcherTimer? _copiedFeedbackTimer;
    private GlobalShortcutService? _shortcuts;
    private IReadOnlyList<ClipboardGroupRow> _groups = [];
    private IReadOnlyList<SourceApplicationRow> _sources = [];

    public bool IsDockOpen => _isDockOpen;

    /// <summary>提前创建 HWND 以立即挂接全局热键与剪贴板监听（用于后台静默启动）。</summary>
    public void EnsureInitialized() => _ = new WindowInteropHelper(this).EnsureHandle();

    /// <summary>后台静默进入屏外常驻热态：预热 WPF 视觉树、Fluent 主题、D3D 着色器、首屏数据与模糊 JIT，全程不抢焦点。</summary>
    public async Task WarmupOffScreenAsync()
    {
        if (_isDockOpen || _hasEverShown || _isWarmingUp) return;
        _isWarmingUp = true;
        try
        {
            var (sx, sy) = GetEffectiveDpiScale();
            var screenBounds = GetTargetMonitorBounds(sx, sy);
            var (_, _, targetWidth) = ComputeTargetPlacement(screenBounds);
            Width = targetWidth;
            EnsureDockGlassClip();

            ShowActivated = false;
            Opacity = 0;
            ParkWindowOffScreen();
            Show();
            _hasEverShown = true;

            _ = Task.Run(LiquidGlassBackdrop.WarmupJit);

            await Dispatcher.Yield(DispatcherPriority.Background);
            if (_isDockOpen) return;

            await ReloadAsync(refreshFilters: true, immediate: true, isHiddenPreload: true);
        }
        catch (Exception ex)
        {
            AppLog.Warn("DockWarmup", "offscreen warmup failed", ex);
        }
        finally
        {
            _isWarmingUp = false;
        }
    }

    public double CardWidth { get; private set; } = 272;

    public event PropertyChangedEventHandler? PropertyChanged;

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
        SyncShadowHostInsets();
        Height = Math.Clamp(settings.DockHeight, MinVisualHeight, MaxVisualHeight) + ShadowPadTop + EffectiveShadowPadBottom;
        ShowInTaskbar = settings.ShowTaskbarIcon;
        SourceInitialized += OnSourceInitialized;
        Closed += OnClosed;
        SourceIconFiles.Published += OnSourceIconPublished;
        Loaded += (_, _) =>
        {
            AppHost.SyncStatusUpdated += OnSyncStatusUpdated;
            AppHost.TransfersUpdated += OnSyncStatusUpdated;
            AppHost.UpdateStateChanged += OnUpdateStateChanged;
            ApplyChromeTheme();
            UpdateScopePills();
            UpdateSyncToolbarIcons();
            UpdateMoreMenuDot();
            UpdateActiveFilterChip();
        };
    }

    private App AppHost => (App)Application.Current;

    private void RunOnUi(Action action)
    {
        if (Dispatcher.CheckAccess()) action();
        else _ = Dispatcher.BeginInvoke(action);
    }

    private void OnSourceIconPublished(string path) => RunOnUi(() => _ = RefreshSourceIconAsync(path));

    private async Task RefreshSourceIconAsync(string path)
    {
        var hash = Path.GetFileNameWithoutExtension(path);
        bool Missing(ClipboardCardModel card) => card.SourceAppIcon is null &&
            string.Equals(card.Row.SourceAppIconHash, hash, StringComparison.OrdinalIgnoreCase);
        if (!_items.Any(Missing)) return;
        var bitmap = await BitmapMemoryCache.LoadAsync(path, sourceIcon: true);
        if (bitmap is null) return;
        foreach (var card in _items.Where(Missing)) card.SourceAppIcon = bitmap;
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

        var currentSettings = AppHost.CurrentSettings;
        var lanEnabled = currentSettings.EffectiveLanEnabled;
        var hasLanOnline = lanEnabled && AppHost.OnlinePeerCount > 0;
        LanStatusIcon.Glyph = lanEnabled ? "Wifi" : "WifiOff";
        LanStatusIcon.IconBrush = hasLanOnline ? okBrush : mutedBrush;
        LanStatusDot.Visibility = Visibility.Collapsed;

        var cloudConfigured = currentSettings.EffectiveHubEnabled;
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
        DockGlassTintLayer.Background = LiquidGlassBackdrop.TintBrush(dark, allowGlass, tintOpacityPercent: _settings.DockGlassTintOpacity);
        DockInnerHighlight.BorderBrush = LiquidGlassBackdrop.InnerHighlightBrush(dark);
        DockOuterRim.BorderBrush = LiquidGlassBackdrop.OuterRimBrush(dark);
        DockDropShadow.Opacity = LiquidGlassBackdrop.ShadowOpacity(dark);
        if (!allowGlass)
        {
            DockBackdropBlurImage.Source = null;
            _capturedBackdropRaw = null;
            _hasBackdropStrip = false;
        }

        // 辅助图标（搜索/新建分组）与未选中标签保持统一柔和灰，避免与当前高亮标签抢焦点。
        var iconTint = UiHelpers.FrozenBrush(dark
            ? Color.FromArgb(0x7A, 0xFF, 0xFF, 0xFF)
            : Color.FromArgb(0x73, 0x0F, 0x17, 0x2A));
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
        ActiveFilterChipText.Foreground = UiHelpers.SecondaryTextBrush(dark);
        EmptyStateText.Foreground = UiHelpers.SecondaryTextBrush(dark);
        EmptyStateIcon.IconBrush = UiHelpers.SecondaryTextBrush(dark);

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
        SelectCard(match, scrollIntoView: true);
        return true;
    }

    public void ApplyGlassAppearance(int blurRadius, int tintOpacity)
    {
        var prevBlur = _settings.DockGlassBlurRadius;
        _settings = _settings with { DockGlassBlurRadius = blurRadius, DockGlassTintOpacity = tintOpacity };
        var dark = WindowMaterialService.IsDarkMode();
        var allowGlass = WindowMaterialService.IsTransparencyAllowed();
        DockGlassTintLayer.Background = LiquidGlassBackdrop.TintBrush(dark, allowGlass, tintOpacityPercent: tintOpacity);
        if (allowGlass && prevBlur != blurRadius && _capturedBackdropRaw is { } raw)
        {
            var blurEpoch = ++_blurRenderEpoch;
            _ = RenderBlurredSliderPreviewAsync(raw, blurRadius, blurEpoch);
        }
    }

    private async Task RenderBlurredSliderPreviewAsync(CapturedBackdropBuffer raw, int blurRadius, int blurEpoch)
    {
        var bmp = await Task.Run(() => LiquidGlassBackdrop.RenderBlurred(raw, blurRadius));
        if (blurEpoch != _blurRenderEpoch || !ReferenceEquals(_capturedBackdropRaw, raw)) return;
        DockBackdropBlurImage.Source = bmp;
    }

    internal void ApplyPreviewGlassAppearance(int blurRadius, int tintOpacity)
    {
        _settings = _settings with { PreviewGlassBlurRadius = blurRadius, PreviewGlassTintOpacity = tintOpacity };
        _previewWindow?.ApplyGlassAppearance(blurRadius, tintOpacity);
    }

    public void ApplySettings(RuntimeSettings settings)
    {
        var prevBottom = EffectiveShadowPadBottom;
        var glassChanged = _settings.DockGlassBlurRadius != settings.DockGlassBlurRadius
            || _settings.DockGlassTintOpacity != settings.DockGlassTintOpacity;
        var needsReload = !string.Equals(_settings.DefaultSort, settings.DefaultSort, StringComparison.Ordinal)
            || CardSettings.From(_settings) != CardSettings.From(settings)
            || !string.Equals(_settings.HubUrl, settings.HubUrl, StringComparison.Ordinal);

        if (glassChanged) ApplyGlassAppearance(settings.DockGlassBlurRadius, settings.DockGlassTintOpacity);
        if (_settings.PreviewGlassBlurRadius != settings.PreviewGlassBlurRadius
            || _settings.PreviewGlassTintOpacity != settings.PreviewGlassTintOpacity)
            _previewWindow?.ApplyGlassAppearance(settings.PreviewGlassBlurRadius, settings.PreviewGlassTintOpacity);
        _settings = settings;
        _sort = settings.DefaultSort;
        ShowInTaskbar = settings.ShowTaskbarIcon;
        SyncShadowHostInsets();
        if (Math.Abs(EffectiveShadowPadBottom - prevBottom) > 0.5)
            Height = Math.Clamp(Height - ShadowPadTop - prevBottom, MinVisualHeight, MaxVisualHeight) + ShadowPadTop + EffectiveShadowPadBottom;
        _shortcuts?.Configure(settings);
        UpdateSyncToolbarIcons();
        UpdateActiveFilterChip();
        if (needsReload)
        {
            _dataDirty = true;
            _filtersDirty = true;
            ScheduleReload();
        }
    }

    public void ScheduleReload(bool refreshFilters = true)
    {
        _dataDirty = true;
        _dataDirtyVersion++;
        if (refreshFilters) _filtersDirty = true;
        if (_isDockOpen)
        {
            _ = ReloadAsync(refreshFilters);
            return;
        }
        // 隐藏态经 90ms 防抖在后台静默预刷新，确保下次热键唤出即最新卡片，消除“先露旧卡再闪跳”
        if (!_hasEverShown) return;
        _hiddenReloadTimer ??= CreateHiddenReloadTimer();
        _hiddenReloadTimer.Stop();
        _hiddenReloadTimer.Start();
    }

    private DispatcherTimer CreateHiddenReloadTimer()
    {
        var timer = new DispatcherTimer(DispatcherPriority.Background, Dispatcher)
        {
            Interval = TimeSpan.FromMilliseconds(90)
        };
        timer.Tick += (_, _) =>
        {
            timer.Stop();
            if (_isDockOpen || !_dataDirty) return;
            _ = ReloadAsync(refreshFilters: _filtersDirty, immediate: true, isHiddenPreload: true);
        };
        return timer;
    }

    /// <summary>高频进度回调原地刷新命中卡片的进度条与速率，零 SQLite 重查且不重建 WPF 视觉树。</summary>
    public void UpdateCardTransferProgress(string syncKey)
    {
        if (!_isDockOpen || _items.Count == 0) return;
        var transfer = AppHost.ActiveTransferFor(syncKey);
        foreach (var card in _items)
        {
            if (string.Equals(card.Row.SyncKey, syncKey, StringComparison.Ordinal))
                card.ApplyLiveTransfer(transfer, notify: true);
        }
    }

    public void ToggleVisibility()
    {
        if (_isDockOpen) { HideDock(); return; }
        ShowDock(applyFocusSearchSetting: true);
    }

    public void ShowDock(bool applyFocusSearchSetting = false)
    {
        if (!_isDockOpen)
        {
            _hiddenReloadTimer?.Stop();
            var epoch = ++_showEpoch;
            _isDockOpen = true;
            var selectionChanged = ApplyOpenSelectionDefaults();
            var shouldResetScroll = _settings.ScrollToTopOnOpen;
            var openSearch = applyFocusSearchSetting && _settings.FocusSearchOnOpen;
            CaptureReturnForeground();
            _ = ShowSnapshotBackdropAsync(epoch, shouldResetScroll, selectionChanged, openSearch);
        }
        else
        {
            if (applyFocusSearchSetting && _settings.FocusSearchOnOpen) OpenSearchAndFocus();
            else ActivateAndFocusSearch();
        }
    }

    /// <summary>
    /// 零闪烁、离主线程并行唤出：窗口仍在屏外且 Opacity=0 时，后台线程同步并行执行背景截屏+行优先模糊与（如脏）SQLite 查库，
    /// 均就绪后一次性落位并等 1 个合成帧提交完即切至 Opacity=1，单次常规激活直通中文 IME。
    /// </summary>
    private async Task ShowSnapshotBackdropAsync(int epoch, bool shouldResetScroll, bool selectionChanged, bool openSearch)
    {
        _isRevealing = true;
        try
        {
            var (sx, sy) = GetEffectiveDpiScale();
            var screenBounds = GetTargetMonitorBounds(sx, sy);
            var (targetLeft, targetTop, targetWidth) = ComputeTargetPlacement(screenBounds);
            var targetHeight = Height;
            var allowGlass = WindowMaterialService.IsTransparencyAllowed();
            var blurRadius = _settings.DockGlassBlurRadius;

            var backdropTask = allowGlass
                ? CaptureDockBackdropAsync(targetLeft, targetTop, targetWidth, targetHeight, sx, sy, screenBounds, blurRadius)
                : Task.FromResult<BackdropCaptureResult?>(null);

            var needReload = _dataDirty || selectionChanged;
            var refreshFilters = _filtersDirty || selectionChanged;
            var capturedDirtyVersion = _dataDirtyVersion;
            var queryText = EffectiveSearchText();
            var onlinePeers = AppHost.OnlinePeerIds;
            Task<IReadOnlyList<ClipboardCardRow>>? queryTask = null;
            CancellationToken reloadToken = default;
            if (needReload)
            {
                _reloadCancellation?.Cancel();
                _reloadCancellation?.Dispose();
                _reloadCancellation = new CancellationTokenSource();
                reloadToken = _reloadCancellation.Token;
                queryTask = _uiStore.QueryCardsAsync(
                    new UiQuery(queryText, _scope, _sourceAppId, _groupId, _sort),
                    onlinePeers,
                    reloadToken);
            }

            var backdrop = await backdropTask;
            IReadOnlyList<ClipboardCardRow>? rows = null;
            if (queryTask is not null)
            {
                try { rows = await queryTask; }
                catch (OperationCanceledException) when (reloadToken.IsCancellationRequested) { }
            }
            if (_showEpoch != epoch || !_isDockOpen) return;

            if (Math.Abs(Width - targetWidth) > 0.5)
            {
                Width = targetWidth;
                EnsureDockGlassClip();
            }
            ApplyCapturedBackdrop(backdrop, allowGlass);

            if (rows is not null)
            {
                ReconcileItems(rows, queryText, onlinePeers.Count > 0);
                UpdateEmptyState(queryText);
                UpdateActiveFilterChip();
                if (_dataDirtyVersion == capturedDirtyVersion) _dataDirty = false;
            }

            Opacity = 0;
            if (!_hasEverShown)
            {
                ShowActivated = false;
                Left = targetLeft;
                Top = targetTop;
                Show();
                _hasEverShown = true;
            }
            else
            {
                // 先在 Opacity=0 且保持穿透态移入屏幕内，避免停在屏外时被 DWM 节流合成帧导致顶满超时
                Left = targetLeft;
                Top = targetTop;
            }

            if (shouldResetScroll && _items.Count > 0)
            {
                // 窗口仍透明时提前落位首卡与滚动条，避免显示首帧闪现旧选中态
                CardList.SelectedIndex = 0;
                FindDescendant<ScrollViewer>(CardList)?.ScrollToHorizontalOffset(0);
            }

            if (openSearch)
            {
                CloseActivePopover();
                SetSearchOpen(true);
            }

            await LiquidGlassBackdrop.WaitForRenderedFramesAsync(Dispatcher, frames: 1, timeoutMs: 30);
            if (_showEpoch != epoch || !_isDockOpen) return;

            SetParkedWindowStyles(parked: false);
            Opacity = 1;
            ActivateAndFocusSearch();

            if (refreshFilters)
                _ = ReloadFiltersSafelyAsync(epoch);
        }
        finally
        {
            if (_showEpoch == epoch) _isRevealing = false;
        }

        if (_showEpoch == epoch && _isDockOpen)
            _ = ReconcileMissingExternalFilesAsync(epoch);
    }

    private async Task ReloadFiltersSafelyAsync(int epoch)
    {
        try
        {
            await ReloadFiltersAsync();
            if (_showEpoch == epoch) _filtersDirty = false;
        }
        catch { }
    }

    /// <summary>唤出底栏后后台轻量核验已下载外置文件是否存在，用户在资源管理器删掉文件后自动恢复可重新下载态。</summary>
    private async Task ReconcileMissingExternalFilesAsync(int epoch)
    {
        var candidates = _items
            .Where(c => c.Row.Kind == "files" && c.Row.RemoteFileState is null && c.FileEntries.Count > 0)
            .Select(c => (
                c.Row.SyncKey,
                c.Row.LocalState,
                CanRedownload: c.Row.SyncOrigin == "remote" || c.Row.BlobCloudAvailable || c.Row.LanConfirmedContent == "complete",
                Paths: c.FileEntries.Select(e => e.FullPath).ToArray()))
            .ToArray();
        if (candidates.Length == 0) return;

        var missingExternalKeys = await Task.Run(() =>
        {
            var heal = new List<string>();
            foreach (var item in candidates)
            {
                if (item.LocalState != "external" || !item.CanRedownload) continue;
                var allMissing = item.Paths.All(p => !File.Exists(p) && !Directory.Exists(p));
                if (allMissing) heal.Add(item.SyncKey);
            }
            return heal;
        });

        if (missingExternalKeys.Count == 0) return;
        foreach (var sk in missingExternalKeys)
        {
            try { await AppHost.MarkExternalFileMissingAsync(sk); } catch { }
        }
        if (_showEpoch == epoch && _isDockOpen)
            await ReloadAsync(refreshFilters: false, immediate: true);
    }

    private void SyncShadowHostInsets()
    {
        var bottom = EffectiveShadowPadBottom;
        DockShadowHost.Margin = new Thickness(ShadowPadX, ShadowPadTop, ShadowPadX, bottom);
        MinHeight = MinVisualHeight + ShadowPadTop + bottom;
        MaxHeight = MaxVisualHeight + ShadowPadTop + bottom;
    }

    private void EnsureDockGlassClip()
    {
        var w = Math.Max(100, Width - ShadowPadX * 2);
        var h = Math.Max(100, Height - ShadowPadTop - EffectiveShadowPadBottom);
        var clip = new RectangleGeometry(new Rect(0, 0, w, h), DockCornerRadius, DockCornerRadius);
        clip.Freeze();
        DockGlassClipHost.Clip = clip;
    }

    private void ActivateAndFocusSearch()
    {
        var self = _dockHwnd != IntPtr.Zero ? _dockHwnd : new WindowInteropHelper(this).Handle;
        if (self != IntPtr.Zero)
            Win32Native.SetForegroundWindow(self);
        Activate();
        FocusSearchBox();
    }

    internal void FocusSearchBox()
    {
        if (!_isDockOpen) return;
        Dispatcher.BeginInvoke(() =>
        {
            if (!_isDockOpen) return;
            SearchBox.Focus();
            Keyboard.Focus(SearchBox);
            SearchBox.CaretIndex = SearchBox.Text.Length;
        }, DispatcherPriority.Input);
    }

    /// <summary>搜索态 Alt + ←/→ 逐字符移动光标（兼容选区折叠与 UTF-16 代理对，匹配 macOS Option + ←/→）。</summary>
    private void MoveSearchCaretByChar(int delta)
    {
        var text = SearchBox.Text ?? string.Empty;
        int next;
        if (SearchBox.SelectionLength > 0)
        {
            next = delta < 0 ? SearchBox.SelectionStart : SearchBox.SelectionStart + SearchBox.SelectionLength;
        }
        else
        {
            var caret = Math.Clamp(SearchBox.CaretIndex, 0, text.Length);
            next = Math.Clamp(caret + delta, 0, text.Length);
            if (delta < 0 && next > 0 && char.IsLowSurrogate(text[next]) && char.IsHighSurrogate(text[next - 1]))
                next--;
            else if (delta > 0 && next < text.Length && char.IsLowSurrogate(text[next]) && char.IsHighSurrogate(text[next - 1]))
                next++;
        }
        SearchBox.SelectionLength = 0;
        SearchBox.CaretIndex = Math.Clamp(next, 0, text.Length);
    }

    private bool ApplyOpenSelectionDefaults()
    {
        var prevScope = _scope;
        var prevGroup = _groupId;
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
        var changed = !string.Equals(prevScope, _scope, StringComparison.Ordinal)
            || !string.Equals(prevGroup, _groupId, StringComparison.Ordinal);
        if (changed)
        {
            UpdateScopePills();
            UpdateActiveFilterChip();
        }
        return changed;
    }

    public async Task ReloadAsync(bool refreshFilters = true, bool immediate = false, bool isHiddenPreload = false)
    {
        _reloadCancellation?.Cancel();
        _reloadCancellation?.Dispose();
        _reloadCancellation = new CancellationTokenSource();
        var cancellation = _reloadCancellation.Token;
        var capturedDirtyVersion = _dataDirtyVersion;
        try
        {
            if (!immediate) await Task.Delay(50, cancellation);
            var queryText = EffectiveSearchText();
            var onlinePeers = AppHost.OnlinePeerIds;
            var rows = await _uiStore.QueryCardsAsync(
                new UiQuery(queryText, _scope, _sourceAppId, _groupId, _sort),
                onlinePeers,
                cancellation);
            if (isHiddenPreload)
            {
                await Dispatcher.Yield(DispatcherPriority.Background);
                if (cancellation.IsCancellationRequested || _isDockOpen) return;
            }
            ReconcileItems(rows, queryText, onlinePeers.Count > 0);
            UpdateEmptyState(queryText);
            UpdateActiveFilterChip();
            if (isHiddenPreload && _settings.ScrollToTopOnOpen && _items.Count > 0)
            {
                CardList.SelectedIndex = 0;
                FindDescendant<ScrollViewer>(CardList)?.ScrollToHorizontalOffset(0);
            }
            if (_dataDirtyVersion == capturedDirtyVersion) _dataDirty = false;
            if (refreshFilters)
            {
                await ReloadFiltersAsync();
                if (!cancellation.IsCancellationRequested) _filtersDirty = false;
            }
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
        var selectedId = Selected?.Id;
        if (rows.Count == 0)
        {
            if (_items.Count > 0) _items.Clear();
            if (_previewWindow is not null) CloseHoverPreview();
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

        // 记录当前尚存于 _items 中的 ID，区分新增项（O(1) 跳过扫描）与少量换位项
        var remainingIds = new HashSet<string>(_items.Count, StringComparer.Ordinal);
        foreach (var item in _items) remainingIds.Add(item.Id);

        for (var targetIdx = 0; targetIdx < rows.Count; targetIdx++)
        {
            var row = rows[targetIdx];
            var transfer = AppHost.ActiveTransferFor(row.SyncKey);
            var existingIdx = -1;
            if (targetIdx < _items.Count && string.Equals(_items[targetIdx].Id, row.Id, StringComparison.Ordinal))
            {
                existingIdx = targetIdx;
            }
            else if (remainingIds.Contains(row.Id))
            {
                for (var j = targetIdx + 1; j < _items.Count; j++)
                {
                    if (string.Equals(_items[j].Id, row.Id, StringComparison.Ordinal))
                    {
                        existingIdx = j;
                        break;
                    }
                }
            }
            if (existingIdx >= 0)
            {
                if (existingIdx != targetIdx) _items.Move(existingIdx, targetIdx);
                var existing = _items[targetIdx];
                if (existing.MatchesSnapshot(row, _settings, queryText, hasOnlineLan, isDark, localDeviceId))
                {
                    existing.Index = targetIdx;
                    existing.ApplyLiveTransfer(transfer, notify: true);
                    continue;
                }
            }

            var created = new ClipboardCardModel(row, _settings, _dataRoot, queryText, hasOnlineLan, transfer, localDeviceId, isDark, targetIdx);
            created.SetCopiedFeedback(string.Equals(row.Id, _copiedFeedbackItemId, StringComparison.Ordinal));
            created.SetCtrlLinkActive(_ctrlPressed);
            if (existingIdx >= 0) _items[targetIdx] = created;
            else _items.Insert(targetIdx, created);
        }

        // 替换实例或移除条目时，按稳定 ID 恢复选中项和预览绑定。
        CardList.SelectedItem = _items.FirstOrDefault(card => card.Id == selectedId) ?? _items[0];
        if (_previewWindow is { } preview)
        {
            var current = _items.FirstOrDefault(card => card.Id == preview.CurrentItemId);
            if (current is null) CloseHoverPreview();
            else preview.DataContext = current;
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
        var activeFg = UiHelpers.FrozenBrush(dark
            ? Color.FromRgb(0xFF, 0xFF, 0xFF)
            : Color.FromRgb(0x11, 0x18, 0x27));
        var mutedFg = UiHelpers.FrozenBrush(dark
            ? Color.FromArgb(0x7A, 0xFF, 0xFF, 0xFF)
            : Color.FromArgb(0x73, 0x0F, 0x17, 0x2A));
        var allIndicator = UiHelpers.FrozenBrush(dark
            ? Color.FromRgb(0xFF, 0xFF, 0xFF)
            : Color.FromRgb(0x18, 0x18, 0x1B));
        var favAmber = UiHelpers.FrozenBrush(Color.FromRgb(0xF5, 0x9E, 0x0B));

        var isAllActive = _groupId is null && _scope != "收藏";
        ScopeAllBtn.Background = Brushes.Transparent;
        ScopeAllBtn.BorderBrush = isAllActive ? allIndicator : Brushes.Transparent;
        ScopeAllBtn.Foreground = isAllActive ? activeFg : mutedFg;
        ScopeAllBtn.FontWeight = isAllActive ? FontWeights.SemiBold : FontWeights.Normal;
        ScopeAllIcon.IconBrush = isAllActive ? activeFg : mutedFg;
        ScopeAllIcon.StrokeThickness = isAllActive ? 2.0 : 1.7;

        var isFavActive = _groupId is null && _scope == "收藏";
        ScopeFavBtn.Background = Brushes.Transparent;
        ScopeFavBtn.BorderBrush = isFavActive ? favAmber : Brushes.Transparent;
        ScopeFavBtn.Foreground = isFavActive ? activeFg : mutedFg;
        ScopeFavBtn.FontWeight = isFavActive ? FontWeights.SemiBold : FontWeights.Normal;
        ScopeFavIcon.Filled = isFavActive;
        ScopeFavIcon.IconBrush = isFavActive ? favAmber : mutedFg;
        ScopeFavIcon.StrokeThickness = isFavActive ? 2.0 : 1.7;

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
        var width = DockCardAppearance.WidthForStrip(e.NewSize.Height);
        if (CardWidth == width) return;
        CardWidth = width;
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(CardWidth)));
    }

    private void OnSourceInitialized(object? sender, EventArgs e)
    {
        var hwnd = new WindowInteropHelper(this).Handle;
        _dockHwnd = hwnd;

        var style = Win32Native.GetWindowLong(hwnd, Win32Native.GWL_EXSTYLE) | Win32Native.WS_EX_TOOLWINDOW;
        style &= ~Win32Native.WS_EX_NOACTIVATE;
        Win32Native.SetWindowLong(hwnd, Win32Native.GWL_EXSTYLE, style);

        var noAnim = 1;
        _ = Win32Native.DwmSetWindowAttribute(hwnd, Win32Native.DWMWA_TRANSITIONS_FORCEDISABLED, ref noAnim, sizeof(int));

        ApplyChromeTheme();

        Win32Native.RegisterClipboardFormat(ClipboardCaptureService.OriginFormat);
        Win32Native.AddClipboardFormatListener(hwnd);
        HwndSource.FromHwnd(hwnd)?.AddHook(WndProc);
        SystemEvents.UserPreferenceChanged += OnUserPreferenceChanged;
        _shortcuts = new GlobalShortcutService(this, ToggleVisibility, AppHost.ShowSettings);
        _shortcuts.Configure(_settings);
    }

    private void OnClosed(object? sender, EventArgs e)
    {
        _isDockOpen = false;
        CloseActivePopover();
        CloseHoverPreview();

        SourceIconFiles.Published -= OnSourceIconPublished;
        AppHost.SyncStatusUpdated -= OnSyncStatusUpdated;
        AppHost.TransfersUpdated -= OnSyncStatusUpdated;
        AppHost.UpdateStateChanged -= OnUpdateStateChanged;
        _hiddenReloadTimer?.Stop();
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
        {
            WindowMaterialService.InvalidateThemeCache();
            Dispatcher.BeginInvoke(RefreshBackdropAndTheme);
        }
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
        {
            WindowMaterialService.InvalidateThemeCache();
            Dispatcher.BeginInvoke(RefreshBackdropAndTheme);
        }
        if (message == Win32Native.WM_SYSKEYDOWN)
        {
            var vk = (int)(wParam.ToInt64() & 0xFFFF);
            if (_searchOpen && !_isImeComposing && Keyboard.Modifiers == ModifierKeys.Alt && vk is 0x25 or 0x27)
                MoveSearchCaretByChar(vk == 0x25 ? -1 : 1);
            handled = true;
        }
        if (message == Win32Native.WM_SYSKEYUP)
            handled = true;
        if (message == Win32Native.WM_MOUSEWHEEL)
        {
            var delta = unchecked((short)((wParam.ToInt64() >> 16) & 0xFFFF));
            if (delta != 0)
            {
                ScrollCardStripBy(-delta * 0.9);
                handled = true;
            }
        }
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

    internal void HandleOwnedPopupDeactivated(Window popup)
    {
        Dispatcher.BeginInvoke(() =>
        {
            if (popup is { IsVisible: true } && !popup.IsActive)
            {
                if (ReferenceEquals(popup, _activePopover)) CloseActivePopover();
                else if (ReferenceEquals(popup, _previewWindow) && _previewWindow.IsInteractive) CloseHoverPreview();
            }

            if (!_isDockOpen || _isRevealing || _isPinned || IsActive) return;
            if (_activePopover is { IsVisible: true, IsActive: true }) return;
            if (_previewWindow is { IsVisible: true, IsInteractive: true, IsActive: true }) return;
            if (HasVisibleModalOrPopupOwnedWindow()) return;
            HideDock(restoreForeground: false);
        }, DispatcherPriority.Background);
    }

    private bool HasVisibleModalOrPopupOwnedWindow()
    {
        foreach (Window owned in OwnedWindows)
        {
            if (owned.IsVisible && owned != _previewWindow && owned != _activePopover)
                return true;
        }
        return false;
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
        var visualTop = Top + ShadowPadTop;
        var visualH = Math.Max(100, Height - ShadowPadTop - EffectiveShadowPadBottom);
        var visualBottom = visualTop + visualH;
        if (visualTop < _capturedStripTop || visualBottom > _capturedStripTop + _capturedStripHeight)
        {
            // 罕见场景向上拖高超出本次实际高度采样时，平滑拉伸已模糊背景避免露边或重采闪烁
            DockBackdropBlurImage.Height = Math.Max(_capturedStripHeight, visualH);
            Canvas.SetTop(DockBackdropBlurImage, 0);
        }
        else
        {
            DockBackdropBlurImage.Height = _capturedStripHeight;
            Canvas.SetTop(DockBackdropBlurImage, _capturedStripTop - visualTop);
        }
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

    /// <summary>后台线程采样目标可见高度（+28 DIP 羽化余量）并完成行优先 3 遍盒式模糊，不阻塞 UI 线程。</summary>
    private Task<BackdropCaptureResult?> CaptureDockBackdropAsync(
        double targetLeft,
        double targetTop,
        double targetWidth,
        double targetHeight,
        double sx,
        double sy,
        Rect screenBounds,
        int blurRadius)
    {
        var visualLeft = targetLeft + ShadowPadX;
        var visualTop = targetTop + ShadowPadTop;
        var visualW = Math.Max(100, targetWidth - ShadowPadX * 2);
        var visualH = Math.Max(100, targetHeight - ShadowPadTop - EffectiveShadowPadBottom);

        // 四边严格钳位在当前显示器物理边界内，杜绝 CopyFromScreen 越界读回屏外纯黑 RGB(0,0,0) 并模糊渗入底边/侧边
        var stripLeft = Math.Max(screenBounds.Left, visualLeft - BackdropBleed);
        var stripTop = Math.Max(screenBounds.Top, visualTop - BackdropBleed);
        var stripRight = Math.Min(screenBounds.Right, visualLeft + visualW + BackdropBleed);
        var stripBottom = Math.Min(screenBounds.Bottom, visualTop + visualH + BackdropBleed);
        var stripW = Math.Max(4, stripRight - stripLeft);
        var stripH = Math.Max(4, stripBottom - stripTop);

        return Task.Run(() =>
        {
            var raw = LiquidGlassBackdrop.CaptureRawHalfRes(
                stripLeft, stripTop, stripW, stripH, sx, sy, transparencyAllowed: true);
            if (raw is null) return null;
            var bmp = LiquidGlassBackdrop.RenderBlurred(raw, blurRadius);
            return bmp is null
                ? null
                : new BackdropCaptureResult(raw, bmp, stripLeft, stripTop, stripW, stripH, visualLeft, visualTop);
        });
    }

    private void ApplyCapturedBackdrop(BackdropCaptureResult? backdrop, bool allowGlass)
    {
        if (!allowGlass || backdrop is null)
        {
            DockBackdropBlurImage.Source = null;
            _capturedBackdropRaw = null;
            _hasBackdropStrip = false;
            return;
        }
        _capturedBackdropRaw = backdrop.Raw;
        DockBackdropBlurImage.Source = backdrop.Blurred;
        _capturedStripTop = backdrop.StripTop;
        _capturedStripHeight = backdrop.StripHeight;
        _hasBackdropStrip = true;
        DockBackdropBlurImage.Width = backdrop.StripWidth;
        DockBackdropBlurImage.Height = backdrop.StripHeight;
        Canvas.SetLeft(DockBackdropBlurImage, backdrop.StripLeft - backdrop.VisualLeft);
        Canvas.SetTop(DockBackdropBlurImage, backdrop.StripTop - backdrop.VisualTop);
    }

    private (double left, double top, double width) ComputeTargetPlacement(Rect screenBounds)
    {
        var visualWidth = Math.Max(680, screenBounds.Width - ShadowPadX * 2);
        if (_settings.WindowPosition == "屏幕居中")
        {
            var w = Math.Min(Math.Max(900, screenBounds.Width - 120), visualWidth) + ShadowPadX * 2;
            var l = screenBounds.Left + (screenBounds.Width - w) / 2;
            var t = screenBounds.Top + (screenBounds.Height - Height) / 2;
            return (l, t, w);
        }
        if (_settings.WindowPosition == "记住上次位置" && _hasEverShown && Left > SystemParameters.VirtualScreenLeft - 500)
        {
            return (Left, Top, Width);
        }
        // 1:1 对齐 macOS FloatingPanelController / DockView：左右各留 16px、底部 0px 直贴屏底、四角统一 26px 大圆角
        var totalW = visualWidth + ShadowPadX * 2;
        return (screenBounds.Left, screenBounds.Bottom - Height, totalW);
    }

    internal Rect GetTargetMonitorBounds()
    {
        var (sx, sy) = GetEffectiveDpiScale();
        return GetTargetMonitorBounds(sx, sy);
    }

    private Rect GetTargetMonitorBounds(double sx, double sy)
    {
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
        SearchBarPanel.Opacity = open ? 1.0 : 0.0;
        SearchBarPanel.IsHitTestVisible = open;
        System.Windows.Controls.Panel.SetZIndex(SearchBarPanel, open ? 10 : -1);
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
        ActivateAndFocusSearch();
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

    private void ParkWindowOffScreen()
    {
        SetParkedWindowStyles(parked: true);
        Left = SystemParameters.VirtualScreenLeft - Math.Max(Width, 1280) - 2000;
        Top = SystemParameters.VirtualScreenTop - Math.Max(Height, 720) - 2000;
    }

    private void SetParkedWindowStyles(bool parked)
    {
        var hwnd = _dockHwnd != IntPtr.Zero ? _dockHwnd : new WindowInteropHelper(this).Handle;
        if (hwnd == IntPtr.Zero) return;
        var style = Win32Native.GetWindowLong(hwnd, Win32Native.GWL_EXSTYLE) | Win32Native.WS_EX_TOOLWINDOW;
        if (parked)
            style |= Win32Native.WS_EX_TRANSPARENT | Win32Native.WS_EX_NOACTIVATE;
        else
            style &= ~(Win32Native.WS_EX_TRANSPARENT | Win32Native.WS_EX_NOACTIVATE);
        Win32Native.SetWindowLong(hwnd, Win32Native.GWL_EXSTYLE, style);
    }

    private void HideDock(bool restoreForeground = true)
    {
        _showEpoch++;
        _isDockOpen = false;
        _isRevealing = false;
        _isImeComposing = false;
        _imeCompositionText = string.Empty;
        CloseActivePopover();
        CloseHoverPreview();
        ClearHoverState();
        UpdateCtrlLinkState(false);

        // 常驻不调用 Hide() 拆建分层窗，改为透明 + 穿透 + 移至屏幕外常驻，彻底消除再次唤出首帧闪烁
        Opacity = 0;
        ParkWindowOffScreen();
        DockBackdropBlurImage.Source = null;
        _capturedBackdropRaw = null;
        _hasBackdropStrip = false;

        if (_settings.ScrollToTopOnOpen && _items.Count > 0)
        {
            // 隐藏后提前瞬时复位首卡与滚动条，避免再次唤出时出现跳回第一张的视觉过程
            CardList.SelectedIndex = 0;
            FindDescendant<ScrollViewer>(CardList)?.ScrollToHorizontalOffset(0);
        }

        if (_settings.ClearSearchOnHide)
        {
            SearchBox.Clear();
            SetSearchOpen(false);
        }

        if (restoreForeground && _returnForeground != IntPtr.Zero)
            Win32Native.SetForegroundWindow(_returnForeground);
    }

    private ClipboardCardModel? Selected => CardList.SelectedItem as ClipboardCardModel;
    private bool _animateCardSelection;

    private static CubicEase CreateCardLiftEase()
    {
        var ease = new CubicEase { EasingMode = EasingMode.EaseOut };
        ease.Freeze();
        return ease;
    }

    private void CardRoot_Loaded(object sender, RoutedEventArgs e)
    {
        if (sender is Border border)
        {
            SyncCardLift(border, animated: false);
            (border.DataContext as ClipboardCardModel)?.EnsureMediaLoaded();
        }
    }

    private void CardRoot_DataContextChanged(object sender, DependencyPropertyChangedEventArgs e)
    {
        if (sender is Border border)
        {
            SyncCardLift(border, animated: false);
            (border.DataContext as ClipboardCardModel)?.EnsureMediaLoaded();
        }
    }

    private static void SyncCardLift(Border cardRoot, bool animated)
    {
        var targetY = cardRoot.DataContext is ClipboardCardModel { IsSelected: true } ? -DockCardAppearance.Lift : 0.0;
        if (cardRoot.RenderTransform is not TranslateTransform transform || transform.IsFrozen)
        {
            // DataTemplate 中静态声明的 Transform 会被 WPF 冻结导致动画崩溃，仅在需要位移或动画时按需挂接可变实例
            if (!animated && targetY == 0.0) return;
            transform = new TranslateTransform();
            cardRoot.RenderTransform = transform;
        }
        ApplyCardLift(transform, targetY, animated);
    }

    private static void ApplyCardLift(TranslateTransform transform, double targetY, bool animated)
    {
        if (!animated)
        {
            transform.BeginAnimation(TranslateTransform.YProperty, null);
            transform.Y = targetY;
            return;
        }
        var animation = new DoubleAnimation
        {
            To = targetY,
            Duration = CardLiftDuration,
            EasingFunction = CardLiftEase,
            FillBehavior = FillBehavior.HoldEnd
        };
        transform.BeginAnimation(TranslateTransform.YProperty, animation, HandoffBehavior.SnapshotAndReplace);
    }

    private void SyncCardLiftForItem(ClipboardCardModel item, bool animated)
    {
        if (CardList.ItemContainerGenerator.ContainerFromItem(item) is not DependencyObject container) return;
        var presenter = FindDescendant<ContentPresenter>(container);
        if (presenter is null || VisualTreeHelper.GetChildrenCount(presenter) == 0) return;
        if (VisualTreeHelper.GetChild(presenter, 0) is Border cardRoot)
            SyncCardLift(cardRoot, animated);
    }

    private void SelectCard(ClipboardCardModel card, bool scrollIntoView = false)
    {
        _animateCardSelection = true;
        try { CardList.SelectedItem = card; }
        finally { _animateCardSelection = false; }
        if (scrollIntoView) CardList.ScrollIntoView(card);
    }

    // ListBox 是唯一选中来源。模型仅将状态投射到模板，容器复用时由 SyncCardLift 复位。
    private void CardList_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (e.OriginalSource != CardList) return;
        foreach (ClipboardCardModel item in e.RemovedItems)
        {
            item.IsSelected = false;
            SyncCardLiftForItem(item, _animateCardSelection);
        }
        foreach (ClipboardCardModel item in e.AddedItems)
        {
            item.IsSelected = true;
            SyncCardLiftForItem(item, _animateCardSelection);
        }
    }
}
