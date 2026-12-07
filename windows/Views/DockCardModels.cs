using System.ComponentModel;
using System.Globalization;
using System.Runtime.CompilerServices;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using Brush = System.Windows.Media.Brush;
using Color = System.Windows.Media.Color;
using ColorConverter = System.Windows.Media.ColorConverter;
using SystemColors = System.Windows.SystemColors;
using PurePaste.Storage;
using PurePaste.Sync;

namespace PurePaste.Views;

public sealed record CardActionModel(string Name, Geometry IconGeometry, Brush? IconBrush, bool IsFilled = false);

public sealed record GroupTabModel(string Id, string DisplayName, bool IsActive)
{
    public Brush TabBackground => IsActive ? UiHelpers.FrozenBrush(Color.FromRgb(0x00, 0x7A, 0xFF)) : Brushes.Transparent;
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
                    if (decodePixelWidth > 0) img.DecodePixelWidth = decodePixelWidth;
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
    private static readonly Brush DangerBrush = UiHelpers.FrozenBrush(Color.FromRgb(0xEF, 0x44, 0x44));
    private static readonly Brush AmberBrush = UiHelpers.FrozenBrush(Color.FromRgb(0xF5, 0x9E, 0x0B));
    private static readonly Brush AccentBlueBrush = UiHelpers.FrozenBrush(Color.FromRgb(0x00, 0x7A, 0xFF));
    private static readonly string[] TransferChangedProps =
    [
        nameof(IsLiveDownloading), nameof(IsLiveTransferring), nameof(CanCancelTransfer),
        nameof(ActiveTransferProgress), nameof(ActiveTransferLeftText), nameof(ActiveTransferRightText),
        nameof(ActiveTransferVisibility), nameof(CanCancelTransferVisibility), nameof(RemoteActionVisibility),
        nameof(LanStatus), nameof(LanBadgeBrush), nameof(LanTooltip), nameof(LanClickable), nameof(LanCursor),
        nameof(HubStatus), nameof(HubBadgeBrush), nameof(HubTooltip), nameof(HubClickable), nameof(HubCursor),
    ];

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
        "html" or "rtf" => "富文本",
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
    public string RemoteActionText => Row.RemoteFileState == "failed" ? "下载失败，点击重试" : "远端文件，点击下载";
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

        DisplaySummary = row.IsSensitive && settings.RedactSecrets
            ? "••••••  敏感内容已脱敏"
            : row.Kind == "files"
                ? string.Join(Environment.NewLine, row.Summary.Split('\n').Take(Math.Max(1, settings.FileCardItemLimit)))
                : row.Summary;

        Subtitle = $"{UiHelpers.FriendlyCardTime(row.UpdatedAt)} · {row.ContentDeviceName}";
        FooterLeft = row.Kind == "text"
            ? $"{row.Summary.Length} 字符 · {row.UseCount} 次"
            : row.Width is not null
                ? $"{row.Width}×{row.Height} · {UiHelpers.FormatBytes(row.SizeBytes ?? 0)}"
                : UiHelpers.FormatBytes(row.SizeBytes ?? 0);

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
        Actions =
        [
            new("复制", LucideIcons.Copy, null),
            new("收藏", LucideIcons.Star, row.IsFavorite ? AmberBrush : null, IsFilled: row.IsFavorite),
            new("置顶", LucideIcons.Pin, row.IsPinned ? AccentBlueBrush : null),
            new("删除", LucideIcons.Trash2, DangerBrush),
        ];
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

    private static Brush? TryParseColorBrush(string text)
    {
        try
        {
            var trimmed = text.Trim();
            if (trimmed.StartsWith('#') && ColorConverter.ConvertFromString(trimmed) is Color c)
                return UiHelpers.FrozenBrush(c);
        }
        catch { }
        return null;
    }

    private static Brush BadgeBrush(CardSyncStatus status) => UiHelpers.FrozenBrush(status switch
    {
        CardSyncStatus.Complete => Color.FromRgb(0x16, 0xA3, 0x4A),
        CardSyncStatus.Partial or CardSyncStatus.Metadata or CardSyncStatus.Syncing => Color.FromRgb(0x02, 0x84, 0xC7),
        CardSyncStatus.Queued => Color.FromRgb(0xD9, 0x77, 0x06),
        CardSyncStatus.Error => Color.FromRgb(0xDC, 0x26, 0x26),
        _ => Color.FromArgb(0x99, 0x80, 0x80, 0x80)
    });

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
        var baseInput = new CardStatusInput(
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
            ActiveTransferProgress: lanActive?.Progress);

        LanStatus = CardStatusProjection.ProjectLan(baseInput);
        HubStatus = CardStatusProjection.ProjectHub(baseInput with
        {
            ChannelEnabled = _settings.HubEnabled && !string.IsNullOrWhiteSpace(_settings.HubUrl),
            HasOnlinePeer = true,
            PushedUpToDate = Row.HubPushedUpToDate,
            ConfirmedContent = Row.HubConfirmedContent,
            AllOnlinePeersComplete = true,
            AnyPeerError = Row.HubLastError,
            ActiveTransferDirection = hubActive?.Direction,
            ActiveTransferProgress = hubActive?.Progress
        });

        if (!notify) return;
        foreach (var prop in TransferChangedProps) Changed(prop);
    }
}
