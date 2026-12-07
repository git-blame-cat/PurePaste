using System.Collections.Concurrent;
using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using Microsoft.Win32;
using Brush = System.Windows.Media.Brush;
using Color = System.Windows.Media.Color;
using ColorConverter = System.Windows.Media.ColorConverter;
using ContextMenu = System.Windows.Controls.ContextMenu;
using SystemColors = System.Windows.SystemColors;
using PurePaste.Clipboard;
using PurePaste.Platform;
using PurePaste.Storage;
using PurePaste.Sync;

namespace PurePaste.Views;

public sealed record CardActionModel(string Name, Geometry IconGeometry, Brush? IconBrush, bool IsFilled = false);

public sealed record GroupTabModel(string Id, string DisplayName, bool IsActive)
{
    public Brush TabBackground => IsActive ? new SolidColorBrush(Color.FromRgb(0x00, 0x7A, 0xFF)) : Brushes.Transparent;
    public Brush TabForeground => IsActive ? Brushes.White : (Application.Current?.TryFindResource("TextFillColorPrimaryBrush") as Brush ?? SystemColors.ControlTextBrush);
    public FontWeight TabFontWeight => IsActive ? FontWeights.SemiBold : FontWeights.Normal;
}

/// <summary>有界异步 LRU 图片内存缓存：避免在 WPF UI 线程执行同步磁盘读取，后台解码并冻结 BitmapImage。</summary>
internal static class BitmapMemoryCache
{
    private const int MaxEntries = 256;
    private static readonly object Gate = new();
    private static readonly Dictionary<string, LinkedListNode<(string Key, BitmapImage? Value)>> Map = new(StringComparer.OrdinalIgnoreCase);
    private static readonly LinkedList<(string Key, BitmapImage? Value)> Lru = new();

    private static string CacheKey(string fullPath, int decodePixelWidth) =>
        decodePixelWidth > 0 ? $"{fullPath}|{decodePixelWidth}" : fullPath;

    public static bool TryGetCached(string? fullPath, out BitmapImage? value, int decodePixelWidth = 0)
    {
        value = null;
        if (string.IsNullOrWhiteSpace(fullPath)) return false;
        var key = CacheKey(fullPath, decodePixelWidth);
        lock (Gate)
        {
            if (!Map.TryGetValue(key, out var node)) return false;
            Lru.Remove(node);
            Lru.AddFirst(node);
            value = node.Value.Value;
            return true;
        }
    }

    public static Task<BitmapImage?> LoadAsync(string? fullPath, int decodePixelWidth = 0, CancellationToken ct = default)
    {
        if (string.IsNullOrWhiteSpace(fullPath)) return Task.FromResult<BitmapImage?>(null);
        if (TryGetCached(fullPath, out var cached, decodePixelWidth)) return Task.FromResult(cached);
        var key = CacheKey(fullPath, decodePixelWidth);
        return Task.Run(() =>
        {
            ct.ThrowIfCancellationRequested();
            BitmapImage? decoded = null;
            if (File.Exists(fullPath))
            {
                try
                {
                    var bytes = File.ReadAllBytes(fullPath);
                    using var ms = new MemoryStream(bytes);
                    var img = new BitmapImage();
                    img.BeginInit();
                    img.CacheOption = BitmapCacheOption.OnLoad;
                    if (decodePixelWidth > 0)
                        img.DecodePixelWidth = decodePixelWidth;
                    img.StreamSource = ms;
                    img.EndInit();
                    img.Freeze();
                    decoded = img;
                }
                catch { }
            }
            Put(key, decoded);
            return decoded;
        }, ct);
    }

    private static void Put(string key, BitmapImage? value)
    {
        lock (Gate)
        {
            if (Map.TryGetValue(key, out var existing))
            {
                existing.Value = (key, value);
                Lru.Remove(existing);
                Lru.AddFirst(existing);
                return;
            }
            var node = new LinkedListNode<(string, BitmapImage?)>((key, value));
            Lru.AddFirst(node);
            Map[key] = node;
            while (Lru.Count > MaxEntries && Lru.Last is { } oldest)
            {
                Lru.RemoveLast();
                Map.Remove(oldest.Value.Key);
            }
        }
    }

    public static void Invalidate()
    {
        lock (Gate)
        {
            Map.Clear();
            Lru.Clear();
        }
    }
}

public sealed class ClipboardCardModel : INotifyPropertyChanged
{
    private bool _isSelected;
    private bool _isHovered;
    private BitmapImage? _sourceAppIcon;
    private BitmapImage? _thumbnailImage;
    private readonly RuntimeSettings _settings;
    private readonly bool _hasOnlineLanPeer;

    public ClipboardCardRow Row { get; }
    public string Id => Row.Id;
    public string TypeLabel => Row.SubKind switch
    {
        "html" => "富文本",
        "rtf" => "富文本",
        "url" => "链接",
        "email" => "邮箱",
        "color" => "颜色",
        "path" => "路径",
        _ => Row.Kind switch { "text" => "文本", "image" => "图片", _ => "文件" }
    };

    public string Subtitle { get; }
    public string DisplaySummary { get; }
    public string NoteText => string.IsNullOrWhiteSpace(Row.Note) ? string.Empty : "✎ " + Row.Note;
    public Visibility NoteVisibility => string.IsNullOrWhiteSpace(Row.Note) ? Visibility.Collapsed : Visibility.Visible;
    public Visibility PinnedVisibility => Row.IsPinned ? Visibility.Visible : Visibility.Collapsed;
    public Visibility FavoriteVisibility => Row.IsFavorite ? Visibility.Visible : Visibility.Collapsed;
    public string FooterLeft { get; }
    public string AccentStart => Row.AccentStart ?? "#2563EB";
    public string AccentEnd => Row.AccentEnd ?? "#1D4ED8";
    public string SourceInitial => string.IsNullOrWhiteSpace(Row.SourceAppName)
        ? "?"
        : Row.SourceAppName[..1].ToUpper(CultureInfo.CurrentCulture);

    public BitmapImage? SourceAppIcon
    {
        get => _sourceAppIcon;
        private set
        {
            if (ReferenceEquals(_sourceAppIcon, value)) return;
            _sourceAppIcon = value;
            Changed();
            Changed(nameof(RealIconVisibility));
            Changed(nameof(FallbackIconVisibility));
        }
    }
    public Visibility RealIconVisibility => SourceAppIcon is not null ? Visibility.Visible : Visibility.Collapsed;
    public Visibility FallbackIconVisibility => SourceAppIcon is null ? Visibility.Visible : Visibility.Collapsed;

    public BitmapImage? ThumbnailImage
    {
        get => _thumbnailImage;
        private set
        {
            if (ReferenceEquals(_thumbnailImage, value)) return;
            _thumbnailImage = value;
            Changed();
            Changed(nameof(ImageVisibility));
            Changed(nameof(TextVisibility));
        }
    }
    public Visibility ImageVisibility => Row.Kind == "image" && ThumbnailImage is not null ? Visibility.Visible : Visibility.Collapsed;
    public Brush? ColorSwatchBrush { get; }
    public Visibility ColorVisibility => ColorSwatchBrush is not null ? Visibility.Visible : Visibility.Collapsed;
    public Visibility TextVisibility => ImageVisibility == Visibility.Collapsed && ColorVisibility == Visibility.Collapsed
        ? Visibility.Visible
        : Visibility.Collapsed;

    public string SearchQuery { get; }
    public CardStatusOutput LanStatus { get; private set; } = default!;
    public CardStatusOutput HubStatus { get; private set; } = default!;
    public Geometry LanIconGeometry => LucideIcons.Wifi;
    public Brush LanBadgeBrush => BadgeBrush(LanStatus.Status);
    public string LanTooltip => LanStatus.Tooltip;
    public bool LanClickable => LanStatus.Action != CardSyncAction.None;
    public System.Windows.Input.Cursor LanCursor => LanClickable ? System.Windows.Input.Cursors.Hand : System.Windows.Input.Cursors.Arrow;

    public Geometry HubIconGeometry => LucideIcons.Cloud;
    public Brush HubBadgeBrush => BadgeBrush(HubStatus.Status);
    public string HubTooltip => HubStatus.Tooltip;
    public bool HubClickable => HubStatus.Action != CardSyncAction.None;
    public System.Windows.Input.Cursor HubCursor => HubClickable ? System.Windows.Input.Cursors.Hand : System.Windows.Input.Cursors.Arrow;

    public bool IsLiveDownloading { get; private set; }
    public bool IsLiveTransferring { get; private set; }
    public bool CanCancelTransfer { get; private set; }
    public double ActiveTransferProgress { get; private set; }
    public string ActiveTransferLeftText { get; private set; } = string.Empty;
    public string ActiveTransferRightText { get; private set; } = string.Empty;
    public Visibility ActiveTransferVisibility => IsLiveTransferring ? Visibility.Visible : Visibility.Collapsed;
    public Visibility CanCancelTransferVisibility => CanCancelTransfer ? Visibility.Visible : Visibility.Collapsed;
    public string RemoteActionText => Row.RemoteFileState == "failed"
        ? "下载失败，点击重试"
        : "远端文件，点击下载";
    public Visibility RemoteActionVisibility => Row.RemoteFileState is null || IsLiveTransferring
        ? Visibility.Collapsed
        : Visibility.Visible;

    public IReadOnlyList<CardActionModel> Actions { get; }
    public bool AlwaysShowActions { get; }
    public Visibility ActionsVisibility => _isHovered || AlwaysShowActions ? Visibility.Visible : Visibility.Collapsed;
    public Visibility MetaRowVisibility => ActionsVisibility == Visibility.Visible ? Visibility.Collapsed : Visibility.Visible;

    public bool IsSelected
    {
        get => _isSelected;
        set
        {
            if (_isSelected == value) return;
            _isSelected = value;
            Changed();
        }
    }

    public ClipboardCardModel(
        ClipboardCardRow row,
        RuntimeSettings settings,
        string dataRoot,
        string searchQuery,
        bool hasOnlineLanPeer,
        LiveTransferState? liveTransfer)
    {
        Row = row;
        _settings = settings;
        _hasOnlineLanPeer = hasOnlineLanPeer;
        SearchQuery = searchQuery;
        ApplyLiveTransfer(liveTransfer, notify: false);
        var rootPrefix = Path.GetFullPath(dataRoot) + Path.DirectorySeparatorChar;

        if (row.IsSensitive && settings.RedactSecrets)
        {
            DisplaySummary = "••••••  敏感内容已脱敏";
        }
        else if (row.Kind == "files")
        {
            DisplaySummary = FormatFilesSummary(row.Summary, settings.FileCardItemLimit);
        }
        else
        {
            DisplaySummary = row.Summary;
        }

        Subtitle = $"{FriendlyTime(row.UpdatedAt)} · {row.ContentDeviceName}";
        FooterLeft = row.Kind == "text"
            ? $"{row.Summary.Length} 字符 · {row.UseCount} 次"
            : row.Width is not null
                ? $"{row.Width}×{row.Height} · {FormatSize(row.SizeBytes ?? 0)}"
                : FormatSize(row.SizeBytes ?? 0);

        if (!string.IsNullOrWhiteSpace(row.SourceAppIconHash))
        {
            var iconPath = Path.Combine(dataRoot, "app-icons", row.SourceAppIconHash + ".png");
            if (BitmapMemoryCache.TryGetCached(iconPath, out var cachedIcon, decodePixelWidth: 120))
                _sourceAppIcon = cachedIcon;
            else
                LoadImageAsync(iconPath, 120, img => SourceAppIcon = img);
        }

        if (row.Kind == "image" && !string.IsNullOrWhiteSpace(row.ThumbnailFile))
        {
            var full = Path.GetFullPath(Path.Combine(dataRoot, row.ThumbnailFile));
            if (full.StartsWith(rootPrefix, StringComparison.OrdinalIgnoreCase))
            {
                if (BitmapMemoryCache.TryGetCached(full, out var cachedThumb, decodePixelWidth: 480))
                    _thumbnailImage = cachedThumb;
                else
                    LoadImageAsync(full, 480, img => ThumbnailImage = img);
            }
        }

        if (row.SubKind == "color" && !(row.IsSensitive && settings.RedactSecrets))
            ColorSwatchBrush = TryParseColorBrush(row.Summary);

        AlwaysShowActions = settings.AlwaysShowCardActions;
        Actions = new[] { "复制", "收藏", "置顶", "删除" }.Select(name => BuildCardAction(name, row.IsFavorite, row.IsPinned)).ToArray();
    }

    public void SetHovered(bool value)
    {
        if (_isHovered == value) return;
        _isHovered = value;
        Changed(nameof(ActionsVisibility));
        Changed(nameof(MetaRowVisibility));
    }

    public bool MatchesSnapshot(ClipboardCardRow row, RuntimeSettings settings, string searchQuery, bool hasOnlineLanPeer) =>
        Row.Equals(row)
        && _hasOnlineLanPeer == hasOnlineLanPeer
        && string.Equals(SearchQuery, searchQuery, StringComparison.Ordinal)
        && ReferenceEquals(_settings, settings);

    private static void LoadImageAsync(string fullPath, int decodePixelWidth, Action<BitmapImage?> assign)
    {
        var dispatcher = Application.Current?.Dispatcher;
        _ = BitmapMemoryCache.LoadAsync(fullPath, decodePixelWidth).ContinueWith(t =>
        {
            if (t.Status != TaskStatus.RanToCompletion || t.Result is null) return;
            var bmp = t.Result;
            if (dispatcher is not null && !dispatcher.CheckAccess())
                dispatcher.BeginInvoke(() => assign(bmp), DispatcherPriority.Background);
            else
                assign(bmp);
        }, TaskScheduler.Default);
    }

    public event PropertyChangedEventHandler? PropertyChanged;
    private void Changed([CallerMemberName] string? name = null) =>
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(name));

    private static string FormatFilesSummary(string summary, int limit) =>
        string.Join(Environment.NewLine, summary.Split('\n').Take(Math.Max(1, limit)));

    private static Brush? TryParseColorBrush(string text)
    {
        try
        {
            var trimmed = text.Trim();
            if (trimmed.StartsWith('#') && ColorConverter.ConvertFromString(trimmed) is Color c)
            {
                var brush = new SolidColorBrush(c);
                brush.Freeze();
                return brush;
            }
        }
        catch { }
        return null;
    }

    private static readonly Brush DangerBrush = FrozenBrush(Color.FromRgb(0xEF, 0x44, 0x44));
    private static readonly Brush AmberBrush = FrozenBrush(Color.FromRgb(0xF5, 0x9E, 0x0B));
    private static readonly Brush AccentBlueBrush = FrozenBrush(Color.FromRgb(0x00, 0x7A, 0xFF));

    private static Brush FrozenBrush(Color c)
    {
        var b = new SolidColorBrush(c);
        b.Freeze();
        return b;
    }

    private static CardActionModel BuildCardAction(string name, bool isFavorite, bool isPinned) => name switch
    {
        "复制" => new(name, LucideIcons.Copy, null),
        "粘贴" => new(name, LucideIcons.ClipboardPaste, null),
        "纯文本粘贴" => new(name, LucideIcons.ClipboardType, null),
        "粘贴路径" => new(name, LucideIcons.FileSymlink, null),
        "复制纯文本" => new(name, LucideIcons.Copy, null),
        "打开链接" => new(name, LucideIcons.ExternalLink, null),
        "发邮件" => new(name, LucideIcons.Mail, null),
        "资源管理器" => new(name, LucideIcons.FolderOpen, null),
        "备注" => new(name, LucideIcons.NotebookPen, null),
        "收藏" => new(name, LucideIcons.Star, isFavorite ? AmberBrush : null, IsFilled: isFavorite),
        "置顶" => new(name, LucideIcons.Pin, isPinned ? AccentBlueBrush : null),
        "删除" => new(name, LucideIcons.Trash2, DangerBrush),
        _ => new(name, LucideIcons.Copy, null),
    };

    private static string FriendlyTime(string value) =>
        DateTimeOffset.TryParse(value, out var time)
            ? time.ToLocalTime().ToString(
                time.LocalDateTime.Date == DateTime.Today
                    ? "HH:mm"
                    : time.Year == DateTime.Today.Year
                        ? "MM-dd HH:mm"
                        : "yyyy-MM-dd")
            : value;

    private static string FormatSize(long bytes) =>
        bytes < 1024 ? $"{bytes} B"
        : bytes < 1024 * 1024 ? $"{bytes / 1024d:F1} KiB"
        : $"{bytes / 1024d / 1024d:F1} MiB";

    private static Brush BadgeBrush(CardSyncStatus status)
    {
        var color = status switch
        {
            CardSyncStatus.Complete => Color.FromRgb(0x16, 0xA3, 0x4A),
            CardSyncStatus.Partial or CardSyncStatus.Metadata or CardSyncStatus.Syncing => Color.FromRgb(0x02, 0x84, 0xC7),
            CardSyncStatus.Queued => Color.FromRgb(0xD9, 0x77, 0x06),
            CardSyncStatus.Error => Color.FromRgb(0xDC, 0x26, 0x26),
            _ => Color.FromArgb(0x99, 0x80, 0x80, 0x80)
        };
        var brush = new SolidColorBrush(color);
        brush.Freeze();
        return brush;
    }

    public void ApplyLiveTransfer(LiveTransferState? liveTransfer, bool notify)
    {
        IsLiveDownloading = liveTransfer is { Direction: "download", State: "running" or "pending" };
        IsLiveTransferring = liveTransfer is { State: "running" or "pending" };
        CanCancelTransfer = IsLiveTransferring && liveTransfer is not null && !liveTransfer.TransferId.StartsWith("lan-serve:", StringComparison.Ordinal);
        ActiveTransferProgress = IsLiveTransferring ? Math.Clamp(liveTransfer!.Progress, 0.02, 1.0) : 0;
        if (IsLiveTransferring && liveTransfer is not null)
        {
            var route = liveTransfer.SourceKind == "lan" ? "局域网" : "云端";
            var action = liveTransfer.Direction == "download" ? "下载" : (liveTransfer.SourceKind == "lan" ? "发送" : "上传");
            var arrow = liveTransfer.Direction == "upload" ? "↑" : "↓";
            ActiveTransferLeftText = $"{arrow} {route}{action}";
            var pct = (int)Math.Round(liveTransfer.Progress * 100);
            var speed = liveTransfer.FormattedSpeed();
            ActiveTransferRightText = speed is not null ? $"{pct}% · {speed}" : $"{pct}%";
        }
        else
        {
            ActiveTransferLeftText = string.Empty;
            ActiveTransferRightText = string.Empty;
        }

        var eligible = Row.SyncEligible && (!Row.IsSensitive || _settings.SyncSensitive);
        var lanActive = liveTransfer is { SourceKind: "lan" } ? liveTransfer : null;
        var hubActive = liveTransfer is { SourceKind: "hub" } ? liveTransfer : null;

        LanStatus = CardStatusProjection.ProjectLan(new CardStatusInput(
            ChannelEnabled: _settings.LanEnabled,
            IsEligible: eligible,
            HasOnlinePeer: _hasOnlineLanPeer,
            PrepState: Row.PrepState,
            PrepError: Row.PrepError,
            Origin: Row.SyncOrigin,
            HasRequiredBlob: Row.HasRequiredBlob,
            LocalAvailable: Row.BlobLocalAvailable,
            LocalState: Row.LocalState,
            CloudBlobPolicy: Row.CloudBlobPolicy,
            CloudBlobAvailable: Row.BlobCloudAvailable,
            PushedUpToDate: Row.LanPushedUpToDate,
            ConfirmedContent: Row.LanConfirmedContent,
            AllOnlinePeersComplete: Row.LanAllComplete,
            AnyPeerError: Row.LanLastError,
            ActiveTransferDirection: lanActive?.Direction,
            ActiveTransferProgress: lanActive?.Progress));

        HubStatus = CardStatusProjection.ProjectHub(new CardStatusInput(
            ChannelEnabled: _settings.HubEnabled && !string.IsNullOrWhiteSpace(_settings.HubUrl),
            IsEligible: eligible,
            HasOnlinePeer: true,
            PrepState: Row.PrepState,
            PrepError: Row.PrepError,
            Origin: Row.SyncOrigin,
            HasRequiredBlob: Row.HasRequiredBlob,
            LocalAvailable: Row.BlobLocalAvailable,
            LocalState: Row.LocalState,
            CloudBlobPolicy: Row.CloudBlobPolicy,
            CloudBlobAvailable: Row.BlobCloudAvailable,
            PushedUpToDate: Row.HubPushedUpToDate,
            ConfirmedContent: Row.HubConfirmedContent,
            AllOnlinePeersComplete: true,
            AnyPeerError: Row.HubLastError,
            ActiveTransferDirection: hubActive?.Direction,
            ActiveTransferProgress: hubActive?.Progress));

        if (!notify) return;
        Changed(nameof(IsLiveDownloading));
        Changed(nameof(IsLiveTransferring));
        Changed(nameof(CanCancelTransfer));
        Changed(nameof(ActiveTransferProgress));
        Changed(nameof(ActiveTransferLeftText));
        Changed(nameof(ActiveTransferRightText));
        Changed(nameof(ActiveTransferVisibility));
        Changed(nameof(CanCancelTransferVisibility));
        Changed(nameof(RemoteActionVisibility));
        Changed(nameof(LanStatus));
        Changed(nameof(LanBadgeBrush));
        Changed(nameof(LanTooltip));
        Changed(nameof(LanClickable));
        Changed(nameof(LanCursor));
        Changed(nameof(HubStatus));
        Changed(nameof(HubBadgeBrush));
        Changed(nameof(HubTooltip));
        Changed(nameof(HubClickable));
        Changed(nameof(HubCursor));
    }
}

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

    private void OnSyncStatusUpdated()
    {
        if (!Dispatcher.CheckAccess())
        {
            _ = Dispatcher.BeginInvoke(UpdateSyncToolbarIcons);
            return;
        }
        UpdateSyncToolbarIcons();
    }

    private void OnUpdateStateChanged()
    {
        if (!Dispatcher.CheckAccess())
        {
            _ = Dispatcher.BeginInvoke(UpdateMoreMenuDot);
            return;
        }
        UpdateMoreMenuDot();
    }

    private void UpdateMoreMenuDot()
    {
        MoreMenuUpdateDot.Visibility = AppHost.AvailableUpdate is not null ? Visibility.Visible : Visibility.Collapsed;
    }

    private void UpdateSyncToolbarIcons()
    {
        var lanEnabled = _settings.LanEnabled;
        var hasLanOnline = lanEnabled && AppHost.OnlinePeerCount > 0;
        LanStatusIcon.Glyph = lanEnabled ? "Wifi" : "WifiOff";
        LanStatusIcon.IconBrush = hasLanOnline ? CreateFrozenBrush(Color.FromRgb(0x22, 0xC5, 0x5E)) : null;

        var cloudConfigured = _settings.HubEnabled && !string.IsNullOrWhiteSpace(_settings.HubUrl);
        CloudStatusIcon.Glyph = cloudConfigured ? "Cloud" : "CloudOff";
        CloudStatusIcon.IconBrush = !cloudConfigured
            ? null
            : AppHost.HubConnectionState switch
            {
                PurePaste.Sync.HubConnectionState.Connected => CreateFrozenBrush(Color.FromRgb(0x22, 0xC5, 0x5E)),
                PurePaste.Sync.HubConnectionState.Connecting => CreateFrozenBrush(Color.FromRgb(0x16, 0x77, 0xFF)),
                _ => CreateFrozenBrush(Color.FromRgb(0xF5, 0x9E, 0x0B)),
            };
    }

    private static Brush CreateFrozenBrush(Color color)
    {
        var b = new SolidColorBrush(color);
        b.Freeze();
        return b;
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
            {
                card.ApplyLiveTransfer(transfer, notify: true);
            }
        }
    }

    public void ToggleVisibility()
    {
        if (IsVisible)
        {
            HideDock();
            return;
        }
        CaptureReturnForeground();
        PositionWindow();
        Show();
        InstallOutsideClickHook();
        ScheduleReload();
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
            var hasOnlineLan = onlinePeers.Count > 0;
            ReconcileItems(rows, queryText, hasOnlineLan);
            SelectById(selectedId ?? _items.FirstOrDefault()?.Id);
            ResultCount.Text = $"{_items.Count} 条";
            if (refreshFilters)
                await ReloadFiltersAsync();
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
            if (!targetIds.Contains(_items[i].Id))
                _items.RemoveAt(i);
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
                if (existingIdx != targetIdx)
                    _items.Move(existingIdx, targetIdx);
                var existing = _items[targetIdx];
                if (existing.MatchesSnapshot(row, _settings, queryText, hasOnlineLan))
                {
                    existing.ApplyLiveTransfer(transfer, notify: true);
                }
                else
                {
                    var wasSelected = existing.IsSelected;
                    var replacement = new ClipboardCardModel(row, _settings, _dataRoot, queryText, hasOnlineLan, transfer)
                    {
                        IsSelected = wasSelected
                    };
                    _items[targetIdx] = replacement;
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
        var activeBg = new SolidColorBrush(Color.FromRgb(0x00, 0x7A, 0xFF));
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
        {
            Dispatcher.BeginInvoke(RefreshBackdropAndTheme);
        }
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
                var data = Marshal.PtrToStructure<Win32Native.MSLLHOOKSTRUCT>(lParam);
                var pt = data.Pt;
                // 先在钩子内快筛主窗口矩形，命中窗口内部零调度成本；落点在外部时再切回 UI 线程复核悬浮预览/菜单/子对话框
                if (_dockHwnd == IntPtr.Zero || !Win32Native.GetWindowRect(_dockHwnd, out var rect) || !rect.Contains(pt.X, pt.Y))
                {
                    Dispatcher.BeginInvoke(() => CheckOutsideClickAndHide(pt), DispatcherPriority.Send);
                }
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
            // "跟随鼠标" or default bottom dock on the monitor currently containing the cursor.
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
            RootSurface.Background = new SolidColorBrush(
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

    private async Task ExecuteActionAsync(string action, ClipboardCardModel? model = null)
    {
        model ??= Selected;
        if (model is null) return;
        var detail = await _uiStore.GetDetailAsync(model.Id);
        if (detail is null) return;

        switch (action)
        {
            case "复制":
                await WriteClipboardAsync(detail, _settings.CopyPlain, false);
                await _mutations.RecordReuseAsync(detail.Id, _settings.UpdateOnReuse);
                PlayCopySound();
                if (_settings.CopyThenHideWindow) HideDock();
                else ScheduleReload();
                break;

            case "复制纯文本":
                await WriteClipboardAsync(detail, true, false);
                await _mutations.RecordReuseAsync(detail.Id, _settings.UpdateOnReuse);
                PlayCopySound();
                if (_settings.CopyThenHideWindow) HideDock();
                else ScheduleReload();
                break;

            case "粘贴":
                await PasteAsync(detail, _settings.PastePlain, detail.Kind == "files" && _settings.PasteFilesAsPath);
                break;

            case "纯文本粘贴":
                await PasteAsync(detail, true, false);
                break;

            case "粘贴路径":
                await PasteAsync(detail, true, true);
                break;

            case "打开链接":
                OpenContent(detail, false);
                break;

            case "发邮件":
                OpenContent(detail, true);
                break;

            case "资源管理器":
                RevealContent(detail);
                break;

            case "备注":
                await EditNoteAsync(model, detail);
                break;

            case "收藏":
                if (await _mutations.UpdateMetadataAsync(model.Id, new Dictionary<string, object?> { ["is_favorite"] = !model.Row.IsFavorite }))
                    await ReloadAsync();
                break;

            case "置顶":
                if (await _mutations.UpdateMetadataAsync(model.Id, new Dictionary<string, object?> { ["is_pinned"] = !model.Row.IsPinned }))
                    await ReloadAsync();
                break;

            case "删除":
                await DeleteAsync(model);
                break;
        }
    }

    private async Task WriteClipboardAsync(ClipboardDetailRow detail, bool plain, bool paths)
    {
        if (detail.Kind == "text")
        {
            if (!plain && detail.RichContent is not null && detail.SubKind is "html" or "rtf")
                await _capture.WriteRichTextAsync(detail.Content, detail.RichContent, detail.SubKind, default, detail.IsSensitive);
            else
                await _capture.WriteTextAsync(detail.Content, detail.Id, default, detail.IsSensitive);
            return;
        }

        if (detail.Kind == "files")
        {
            var files = JsonSerializer.Deserialize<string[]>(detail.Content) ?? [];
            if (paths) await _capture.WriteTextAsync(string.Join(Environment.NewLine, files), detail.Id, default, detail.IsSensitive);
            else await _capture.WriteFilesAsync(files);
            return;
        }

        var imagePath = ResolveDataPath(detail.Content);
        if (!File.Exists(imagePath)) throw new FileNotFoundException("图片尚未下载。", imagePath);
        using var stream = File.OpenRead(imagePath);
        var image = BitmapFrame.Create(stream, BitmapCreateOptions.PreservePixelFormat, BitmapCacheOption.OnLoad);
        image.Freeze();
        await _capture.WriteImageAsync(image, default, detail.IsSensitive);
    }

    private async Task PasteAsync(ClipboardDetailRow detail, bool plain, bool paths)
    {
        if (_returnForeground == IntPtr.Zero)
        {
            MessageBox.Show(this, "未找到可恢复的目标窗口，请重新唤出 PurePaste 后再粘贴。", "无法粘贴", MessageBoxButton.OK, MessageBoxImage.Information);
            return;
        }
        if (UacHandoffService.TargetNeedsElevation(_returnForeground))
        {
            var answer = MessageBox.Show(
                this,
                "目标窗口正在以管理员权限运行。Windows 会阻止当前权限的 PurePaste 向其发送粘贴按键。是否以管理员权限重启 PurePaste？",
                "需要权限交接", MessageBoxButton.YesNo, MessageBoxImage.Information);
            if (answer == MessageBoxResult.Yes && UacHandoffService.RestartElevated())
                AppHost.ExitApplication();
            return;
        }

        await WriteClipboardAsync(detail, plain, paths);
        await _mutations.RecordReuseAsync(detail.Id, _settings.UpdateOnReuse);
        UninstallOutsideClickHook();
        Hide();
        CloseHoverPreview();
        EndEditing(false);

        if (!await RestoreForegroundAsync(_returnForeground))
        {
            Show();
            InstallOutsideClickHook();
            MessageBox.Show(this, "Windows 未能在限定时间内恢复目标窗口焦点，已取消按键注入。", "无法粘贴", MessageBoxButton.OK, MessageBoxImage.Information);
            return;
        }
        Win32Native.SendPasteShortcut();
    }

    private static async Task<bool> RestoreForegroundAsync(IntPtr target)
    {
        for (var attempt = 0; attempt < 6; attempt++)
        {
            Win32Native.SetForegroundWindow(target);
            await Task.Delay(20);
            if (Win32Native.GetForegroundWindow() == target) return true;
        }
        return false;
    }

    private void PlayCopySound()
    {
        if (_settings.CopySound) System.Media.SystemSounds.Asterisk.Play();
    }

    private async Task EditNoteAsync(ClipboardCardModel model, ClipboardDetailRow detail)
    {
        BeginEditing(SearchBox);
        var note = DialogSupport.Prompt(this, "备注", "为此条目添加备注：", detail.Note, true);
        if (note is not null
            && await _mutations.UpdateMetadataAsync(
                model.Id,
                new Dictionary<string, object?> { ["note"] = string.IsNullOrWhiteSpace(note) ? null : note.Trim() }))
        {
            await ReloadAsync();
        }
    }

    private async Task DeleteAsync(ClipboardCardModel model)
    {
        if ((model.Row.IsFavorite && !_settings.DeleteFavoriteItems)
            || (model.Row.IsPinned && !_settings.DeletePinnedItems))
        {
            MessageBox.Show(this, "当前删除保护策略不允许删除该条目。", "删除保护", MessageBoxButton.OK, MessageBoxImage.Information);
            return;
        }
        if ((_settings.ConfirmDelete || model.Row.IsFavorite || model.Row.IsPinned)
            && MessageBox.Show(this, "确定删除此条剪贴板记录吗？", "确认删除", MessageBoxButton.YesNo, MessageBoxImage.Warning) != MessageBoxResult.Yes)
        {
            return;
        }
        if (await _mutations.DeleteAsync(
            model.Id, _settings.DeleteFavoriteItems, _settings.DeleteFavoriteItemsOnlyInFavoriteGroup, _scope == "收藏"))
        {
            await ReloadAsync();
        }
    }

    private static void OpenContent(ClipboardDetailRow detail, bool email)
    {
        var target = detail.Content.Trim();
        if (email)
        {
            if (!target.StartsWith("mailto:", StringComparison.OrdinalIgnoreCase)) target = "mailto:" + target;
        }
        else
        {
            if (target.StartsWith("www.", StringComparison.OrdinalIgnoreCase)) target = "https://" + target;
            if (!Uri.TryCreate(target, UriKind.Absolute, out _)) return;
        }
        Process.Start(new ProcessStartInfo(target) { UseShellExecute = true });
    }

    private void RevealContent(ClipboardDetailRow detail)
    {
        var path = detail.Kind == "files"
            ? JsonSerializer.Deserialize<string[]>(detail.Content)?.FirstOrDefault()
            : detail.Kind == "image"
                ? ResolveDataPath(detail.Content)
                : detail.SubKind == "path"
                    ? detail.Content.Trim()
                    : null;
        if (path is null || (!File.Exists(path) && !Directory.Exists(path))) return;
        Process.Start(new ProcessStartInfo("explorer.exe", File.Exists(path) ? $"/select,\"{path}\"" : $"\"{path}\"")
        {
            UseShellExecute = true
        });
    }

    private string ResolveDataPath(string relative) => AppHost.ResolveDataPath(relative);

    private void ShowHoverPreview(ClipboardCardModel model)
    {
        CloseHoverPreview();
        _ = Dispatcher.InvokeAsync(async () =>
        {
            var detail = await _uiStore.GetDetailAsync(model.Id);
            if (detail is null || _hoverCard != model || !IsVisible) return;
            _hoverPreviewWindow = ManagementWindows.CreateNonModalPreview(AppHost, detail, this);
            _hoverPreviewWindow.Show();
        });
    }

    private void CloseHoverPreview()
    {
        _hoverTimer?.Stop();
        if (_hoverPreviewWindow is not null)
        {
            try { _hoverPreviewWindow.Close(); } catch { }
            _hoverPreviewWindow = null;
        }
    }

    private void SearchToggle_Click(object sender, RoutedEventArgs e)
    {
        if (SearchCapsule.Visibility == Visibility.Visible)
        {
            SearchBox.Clear();
            SearchCapsule.Visibility = Visibility.Collapsed;
            EndEditing(false);
        }
        else
        {
            OpenSearchAndFocus();
        }
    }

    private void ClearSearch_Click(object sender, RoutedEventArgs e)
    {
        SearchBox.Clear();
        SearchCapsule.Visibility = Visibility.Collapsed;
        EndEditing(false);
    }

    private void FilterMenu_Click(object sender, RoutedEventArgs e)
    {
        var menu = new ContextMenu();
        var sortHeader = new MenuItem { Header = "排序方式", IsEnabled = false };
        menu.Items.Add(sortHeader);
        foreach (var sortOption in new[] { "最近使用", "创建时间", "使用次数" })
        {
            var item = new MenuItem { Header = sortOption, IsCheckable = true, IsChecked = _sort == sortOption };
            item.Click += async (_, _) => { _sort = sortOption; await ReloadAsync(); };
            menu.Items.Add(item);
        }

        menu.Items.Add(new Separator());
        var srcHeader = new MenuItem { Header = "按来源应用筛选", IsEnabled = false };
        menu.Items.Add(srcHeader);
        var allSrc = new MenuItem { Header = "全部来源", IsCheckable = true, IsChecked = _sourceAppId is null };
        allSrc.Click += async (_, _) => { _sourceAppId = null; await ReloadAsync(); };
        menu.Items.Add(allSrc);

        foreach (var src in _sources.Take(15))
        {
            var item = new MenuItem
            {
                Header = $"{src.Name} ({src.ItemCount})",
                IsCheckable = true,
                IsChecked = _sourceAppId == src.Id
            };
            var capturedId = src.Id;
            item.Click += async (_, _) => { _sourceAppId = capturedId; await ReloadAsync(); };
            menu.Items.Add(item);
        }

        menu.PlacementTarget = FilterMenuBtn;
        menu.Placement = PlacementMode.Bottom;
        menu.IsOpen = true;
    }

    private void MoreMenu_Click(object sender, RoutedEventArgs e)
    {
        var menu = new ContextMenu();
        if (AppHost.AvailableUpdate is { } upd)
        {
            var updateItem = new MenuItem
            {
                Header = AppHost.IsUpdateReady ? $"重启更新到 v{upd.VersionText}" : $"发现新版本 v{upd.VersionText}…"
            };
            updateItem.Click += async (_, _) =>
            {
                if (AppHost.IsUpdateReady) await AppHost.InstallAvailableUpdateAsync();
                else AppHost.ShowSettings(5);
            };
            menu.Items.Add(updateItem);
            menu.Items.Add(new Separator());
        }
        var settingsItem = new MenuItem { Header = "设置 (Ctrl+,)" };
        settingsItem.Click += (_, _) => AppHost.ShowSettings();
        menu.Items.Add(settingsItem);

        var shortcutsItem = new MenuItem { Header = "快捷键一览 (Ctrl+K)" };
        shortcutsItem.Click += (_, _) => ManagementWindows.ShowShortcutHelp(this);
        menu.Items.Add(shortcutsItem);

        var groupsItem = new MenuItem { Header = "管理分组 (Ctrl+N)" };
        groupsItem.Click += (_, _) => AppHost.ShowGroupManager();
        menu.Items.Add(groupsItem);

        menu.Items.Add(new Separator());
        var reconnectItem = new MenuItem { Header = "立即重连同步" };
        reconnectItem.Click += (_, _) => AppHost.ForceReconnect();
        menu.Items.Add(reconnectItem);

        menu.PlacementTarget = MoreMenuBtn;
        menu.Placement = PlacementMode.Bottom;
        menu.IsOpen = true;
    }

    private void CardList_PreviewMouseWheel(object sender, MouseWheelEventArgs e)
    {
        var scroller = FindDescendant<ScrollViewer>(CardList);
        if (scroller is null) return;
        scroller.ScrollToHorizontalOffset(scroller.HorizontalOffset - e.Delta * 0.85);
        e.Handled = true;
    }

    private void SearchBox_PreviewMouseDown(object sender, MouseButtonEventArgs e) => BeginEditing(SearchBox);
    private void SearchBox_GotKeyboardFocus(object sender, KeyboardFocusChangedEventArgs e) => BeginEditing(SearchBox);
    private async void SearchBox_TextChanged(object sender, TextChangedEventArgs e)
    {
        _imeCompositionText = string.Empty;
        await ReloadAsync(refreshFilters: false);
    }

    private void SearchBox_PreviewTextInputUpdate(object sender, TextCompositionEventArgs e)
    {
        var comp = !string.IsNullOrEmpty(e.TextComposition.CompositionText) ? e.TextComposition.CompositionText : e.Text;
        if (string.Equals(_imeCompositionText, comp, StringComparison.Ordinal)) return;
        _imeCompositionText = comp ?? string.Empty;
        ScheduleReload(refreshFilters: false);
    }

    private void SearchBox_PreviewTextInputCommit(object sender, TextCompositionEventArgs e)
    {
        if (!string.IsNullOrEmpty(_imeCompositionText))
        {
            _imeCompositionText = string.Empty;
            ScheduleReload(refreshFilters: false);
        }
    }

    private string EffectiveSearchText()
    {
        var committed = SearchBox.Text ?? string.Empty;
        if (string.IsNullOrEmpty(_imeCompositionText)) return committed;
        // 中文输入法组合态（未上屏拼音）期间实时拼接组合串参与检索，不回写 SearchBox.Text 以免打断选词。
        var comp = _imeCompositionText.Replace("'", string.Empty);
        if (string.IsNullOrEmpty(comp)) return committed;
        var caret = Math.Clamp(SearchBox.CaretIndex, 0, committed.Length);
        return committed.Insert(caret, comp);
    }

    private async void ScopeButton_Click(object sender, RoutedEventArgs e)
    {
        _scope = Convert.ToString(((Button)sender).Tag) ?? "全部";
        _groupId = null;
        UpdateScopePills();
        await ReloadAsync();
    }

    private async void GroupButton_Click(object sender, RoutedEventArgs e)
    {
        _groupId = Convert.ToString(((Button)sender).Tag);
        UpdateScopePills();
        await ReloadAsync();
    }

    private void PinButton_Click(object sender, RoutedEventArgs e)
    {
        _isPinned = !_isPinned;
        if (_isPinned) UninstallOutsideClickHook();
        else if (IsVisible) InstallOutsideClickHook();
        PinButton.Background = _isPinned ? new SolidColorBrush(Color.FromArgb(0x30, 0x00, 0x7A, 0xFF)) : Brushes.Transparent;
        PinButton.ToolTip = _isPinned ? "取消窗口置顶（Ctrl+P）" : "窗口置顶（Ctrl+P）";
    }

    private void TransfersButton_Click(object sender, RoutedEventArgs e) => AppHost.ShowTransferCenter();
    private void LanStatusButton_Click(object sender, RoutedEventArgs e) => AppHost.ShowLanStatus();
    private void CloudStatusButton_Click(object sender, RoutedEventArgs e) => AppHost.ShowCloudStatus();
    private void ManageGroups_Click(object sender, RoutedEventArgs e) => AppHost.ShowGroupManager();

    private async void ContextAction_Click(object sender, RoutedEventArgs e)
    {
        if (sender is MenuItem { Tag: string action, DataContext: ClipboardCardModel model })
            await ExecuteActionAsync(action, model);
    }

    private async void CardAction_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: string action } button) return;
        var card = FindAncestor<Border>(button)?.DataContext as ClipboardCardModel;
        await ExecuteActionAsync(action, card);
    }

    private async void LanStatusBadge_Click(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        if (sender is not Button { DataContext: ClipboardCardModel model }) return;
        await HandleSyncBadgeActionAsync(model, "lan", model.LanStatus.Action);
    }

    private async void HubStatusBadge_Click(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        if (sender is not Button { DataContext: ClipboardCardModel model }) return;
        await HandleSyncBadgeActionAsync(model, "hub", model.HubStatus.Action);
    }

    private async Task HandleSyncBadgeActionAsync(ClipboardCardModel model, string channel, CardSyncAction action)
    {
        if (action == CardSyncAction.None) return;
        try
        {
            if (action == CardSyncAction.Download)
                await AppHost.RequestRemoteFileAsync(model.Row.SyncKey);
            else
                await AppHost.RequestManualSyncAsync(model.Row.SyncKey, channel);
            await ReloadAsync();
        }
        catch (Exception ex)
        {
            MessageBox.Show(this, ex.Message, "同步操作失败", MessageBoxButton.OK, MessageBoxImage.Warning);
        }
    }

    private async void RemoteDownload_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { DataContext: ClipboardCardModel model }) return;
        if (model.IsLiveDownloading) AppHost.ShowTransferCenter();
        else
        {
            await AppHost.RequestRemoteFileAsync(model.Row.SyncKey);
            await ReloadAsync();
        }
    }

    private async void CancelTransfer_Click(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        if (sender is not Button { DataContext: ClipboardCardModel model }) return;
        await AppHost.CancelTransferAsync(model.Row.SyncKey);
        await ReloadAsync();
    }

    private void Card_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (sender is not Border { DataContext: ClipboardCardModel model }) return;
        SelectById(model.Id);
        var trigger = (_settings.ClickAction.StartsWith("单击", StringComparison.Ordinal) && e.ClickCount == 1)
            || (_settings.ClickAction.StartsWith("双击", StringComparison.Ordinal) && e.ClickCount == 2);
        if (trigger)
            _ = ExecuteActionAsync(_settings.ClickAction.Contains("复制", StringComparison.Ordinal) ? "复制" : "粘贴", model);
    }

    private void Card_MouseDown(object sender, MouseButtonEventArgs e)
    {
        if (e.ChangedButton != MouseButton.Middle || sender is not Border { DataContext: ClipboardCardModel model }) return;
        var action = _settings.MiddleClickAction switch
        {
            "粘贴" => "粘贴",
            "纯文本粘贴" => "纯文本粘贴",
            "复制" => "复制",
            "纯文本复制" => "复制纯文本",
            _ => null
        };
        if (action is not null) _ = ExecuteActionAsync(action, model);
    }

    private void Card_MouseEnter(object sender, MouseEventArgs e)
    {
        if (sender is not Border { DataContext: ClipboardCardModel model }) return;
        model.SetHovered(true);
        _hoverCard = model;
        if (!_settings.HoverPreview) return;
        _hoverTimer?.Stop();
        _hoverTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(_settings.HoverPreviewDelayMs) };
        _hoverTimer.Tick += (_, _) =>
        {
            _hoverTimer?.Stop();
            if (_hoverCard == model && IsVisible) ShowHoverPreview(model);
        };
        _hoverTimer.Start();
    }

    private void Card_MouseLeave(object sender, MouseEventArgs e)
    {
        if (sender is Border { DataContext: ClipboardCardModel model }) model.SetHovered(false);
        _hoverCard = null;
        CloseHoverPreview();
    }

    private void HeightThumb_DragDelta(object sender, DragDeltaEventArgs e)
    {
        var bottom = Top + Height;
        Height = Math.Clamp(Height - e.VerticalChange, MinHeight, MaxHeight);
        Top = bottom - Height;
    }

    private void HeightThumb_DragCompleted(object sender, DragCompletedEventArgs e) =>
        AppHost.SaveDockHeight(Height);

    private void Window_Deactivated(object sender, EventArgs e)
    {
        if (_isPinned) return;
        var hasOwnedDialog = OwnedWindows.Cast<Window>()
            .Any(w => w.IsVisible && w != _hoverPreviewWindow);
        if (!hasOwnedDialog) HideDock();
    }

    private async void Window_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        // Never hijack Chinese IME composition keys!
        if (e.Key == Key.ImeProcessed || e.Key == Key.DeadCharProcessed) return;

        var inSearch = SearchBox.IsKeyboardFocusWithin;
        var control = Keyboard.Modifiers.HasFlag(ModifierKeys.Control);

        if (e.Key == Key.Escape)
        {
            if (_hoverPreviewWindow is not null) { CloseHoverPreview(); e.Handled = true; return; }
            if (!string.IsNullOrEmpty(SearchBox.Text)) { SearchBox.Clear(); e.Handled = true; return; }
            HideDock();
            e.Handled = true;
            return;
        }

        if (control && e.Key == Key.F) { OpenSearchAndFocus(); e.Handled = true; return; }
        if (control && e.Key == Key.K) { ManagementWindows.ShowShortcutHelp(this); e.Handled = true; return; }
        if (control && e.Key == Key.P) { PinButton_Click(PinButton, new RoutedEventArgs()); e.Handled = true; return; }
        if (control && e.Key == Key.OemComma) { AppHost.ShowSettings(); e.Handled = true; return; }
        if (control && e.Key == Key.N) { AppHost.ShowGroupManager(); e.Handled = true; return; }
        if (control && e.Key == Key.Q)
        {
            _scope = _scope == "收藏" ? "全部" : "收藏";
            _groupId = null;
            UpdateScopePills();
            await ReloadAsync();
            e.Handled = true;
            return;
        }

        // While typing inside SearchBox, allow standard text editing keys (Space, Delete, Backspace, Left/Right, Ctrl+C/V/A/X).
        if (inSearch)
        {
            if (e.Key == Key.Enter)
            {
                await ExecuteActionAsync(control ? "纯文本粘贴" : "粘贴");
                e.Handled = true;
            }
            return;
        }

        if (control && e.Key == Key.O) { await ExecuteActionAsync("打开链接"); e.Handled = true; return; }
        if (control && e.Key == Key.M) { await ExecuteActionAsync("备注"); e.Handled = true; return; }
        if (control && e.Key == Key.D) { await ExecuteActionAsync("收藏"); e.Handled = true; return; }
        if (control && e.Key == Key.T) { await ExecuteActionAsync("置顶"); e.Handled = true; return; }
        if (control && e.Key == Key.Enter) { await ExecuteActionAsync("纯文本粘贴"); e.Handled = true; return; }
        if (control && e.Key == Key.C) { await ExecuteActionAsync("复制"); e.Handled = true; return; }
        if (control && (e.Key is >= Key.D0 and <= Key.D9))
        {
            var index = e.Key == Key.D0 ? 9 : e.Key - Key.D1;
            if (index < _items.Count) await ExecuteActionAsync("粘贴", _items[index]);
            e.Handled = true;
            return;
        }
        if (e.Key == Key.Enter) { await ExecuteActionAsync("粘贴"); e.Handled = true; return; }
        if (e.Key == Key.Delete || (control && e.Key == Key.Back)) { await ExecuteActionAsync("删除"); e.Handled = true; return; }
        if (e.Key == Key.Space && _settings.SpacePreview && Selected is { } selected)
        {
            await AppHost.ShowPreviewAsync(selected.Id, this);
            e.Handled = true;
            return;
        }
        if (e.Key is Key.Left or Key.Right)
        {
            MoveSelection(e.Key == Key.Right ? 1 : -1);
            e.Handled = true;
            return;
        }
        if (e.Key is Key.Up or Key.Down)
        {
            var index = Array.IndexOf(Scopes, _scope);
            index = (index + (e.Key == Key.Down ? 1 : -1) + Scopes.Length) % Scopes.Length;
            _scope = Scopes[index];
            _groupId = null;
            UpdateScopePills();
            await ReloadAsync();
            e.Handled = true;
        }
    }

    private void MoveSelection(int delta)
    {
        if (_items.Count == 0) return;
        var index = Selected is null ? 0 : _items.IndexOf(Selected);
        index = Math.Clamp(index + delta, 0, _items.Count - 1);
        SelectById(_items[index].Id);
        CardList.ScrollIntoView(_items[index]);
    }

    private static T? FindAncestor<T>(DependencyObject start) where T : DependencyObject
    {
        for (var current = start; current is not null; current = VisualTreeHelper.GetParent(current))
            if (current is T match) return match;
        return null;
    }

    private static T? FindDescendant<T>(DependencyObject start) where T : DependencyObject
    {
        var count = VisualTreeHelper.GetChildrenCount(start);
        for (var i = 0; i < count; i++)
        {
            var child = VisualTreeHelper.GetChild(start, i);
            if (child is T match) return match;
            var nested = FindDescendant<T>(child);
            if (nested is not null) return nested;
        }
        return null;
    }
}
