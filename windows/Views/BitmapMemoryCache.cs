using System.Windows.Media.Imaging;

namespace PurePaste.Views;

/// <summary>有界异步 LRU 图片内存缓存，在后台解码并冻结位图。</summary>
internal static class BitmapMemoryCache
{
    private const int MaxEntries = 256;
    private static readonly object Gate = new();
    private static readonly Dictionary<string, LinkedListNode<(string Key, BitmapSource Value)>> Map = new(StringComparer.OrdinalIgnoreCase);
    private static readonly LinkedList<(string Key, BitmapSource Value)> Lru = new();

    private static string CacheKey(string fullPath, int decodePixelWidth, bool sourceIcon) =>
        sourceIcon ? $"icon|{fullPath}" : decodePixelWidth > 0 ? $"{fullPath}|{decodePixelWidth}" : fullPath;

    private static bool TryGetCached(string key, out BitmapSource? value)
    {
        value = null;
        lock (Gate)
        {
            if (!Map.TryGetValue(key, out var node)) return false;
            Lru.Remove(node);
            Lru.AddFirst(node);
            value = node.Value.Value;
            return true;
        }
    }

    public static Task<BitmapSource?> LoadAsync(string? fullPath, int decodePixelWidth = 0, CancellationToken ct = default, bool sourceIcon = false)
    {
        if (string.IsNullOrWhiteSpace(fullPath)) return Task.FromResult<BitmapSource?>(null);
        var key = CacheKey(fullPath, decodePixelWidth, sourceIcon);
        if (TryGetCached(key, out var cached)) return Task.FromResult(cached);
        return Task.Run(() =>
        {
            ct.ThrowIfCancellationRequested();
            BitmapSource? decoded = null;
            if (File.Exists(fullPath))
            {
                try
                {
                    var bytes = File.ReadAllBytes(fullPath);
                    using var ms = new MemoryStream(bytes);
                    var img = new BitmapImage();
                    img.BeginInit();
                    img.CacheOption = BitmapCacheOption.OnLoad;
                    if (sourceIcon) SourceIconRenderer.ConfigureDecode(img, ms);
                    else if (decodePixelWidth > 0) img.DecodePixelWidth = decodePixelWidth;
                    img.StreamSource = ms;
                    img.EndInit();
                    img.Freeze();
                    decoded = sourceIcon ? SourceIconRenderer.Fit(img) : img;
                }
                catch { }
            }
            // 可选图标和缩略图可能晚于卡片到达，失败结果不能占用缓存键。
            if (decoded is not null) Put(key, decoded);
            return decoded;
        }, ct);
    }

    private static void Put(string key, BitmapSource value)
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
            var node = new LinkedListNode<(string, BitmapSource)>((key, value));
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
