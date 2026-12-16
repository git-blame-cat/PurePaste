using System.Collections.Concurrent;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using PurePaste.Crypto;
using PurePaste.Platform;
using PurePaste.Storage;

namespace PurePaste.Clipboard;

/// <summary>提取原始应用图标，使用未加显示衬底的像素计算卡片配色。</summary>
public static class AppIconAccentExtractor
{
    private static readonly ConcurrentDictionary<string, (string? IconPath, string? IconHash, string? AccentStart, string? AccentEnd)> Cache =
        new(StringComparer.OrdinalIgnoreCase);

    public static (string? IconPath, string? IconHash, string? AccentStart, string? AccentEnd) ExtractIconAndAccent(
        string? exePath, string iconRoot)
    {
        if (string.IsNullOrWhiteSpace(exePath) || !File.Exists(exePath))
            return (null, null, null, null);

        if (Cache.TryGetValue(exePath, out var cached)
            && (cached.IconPath is null || File.Exists(cached.IconPath)))
        {
            return cached;
        }

        try
        {
            using var rawBitmap = ExtractBestExeBitmap(exePath);
            if (rawBitmap is null)
                return (null, null, null, null);

            var (accentStart, accentEnd) = ExtractDominantGradient(rawBitmap);

            using var ms = new MemoryStream();
            rawBitmap.Save(ms, ImageFormat.Png);
            var bytes = ms.ToArray();
            var hash = SyncCrypto.Sha256Hex(bytes);
            var target = Path.Combine(iconRoot, hash + ".png");
            if (!File.Exists(target))
            {
                Directory.CreateDirectory(iconRoot);
                var tmp = target + "." + Guid.NewGuid().ToString("N") + ".tmp";
                File.WriteAllBytes(tmp, bytes);
                File.Move(tmp, target, overwrite: true);
                SourceIconFiles.NotifyPublished(target);
            }

            var result = ((string?)target, (string?)hash, (string?)accentStart, (string?)accentEnd);
            Cache[exePath] = result;
            return result;
        }
        catch
        {
            return (null, null, null, null);
        }
    }

    public static (string Start, string End)? ExtractDominantGradientFromFile(string pngPath)
    {
        if (string.IsNullOrWhiteSpace(pngPath) || !File.Exists(pngPath))
            return null;
        try
        {
            var bytes = File.ReadAllBytes(pngPath);
            using var ms = new MemoryStream(bytes);
            using var bmp = new Bitmap(ms);
            return ExtractDominantGradient(bmp);
        }
        catch
        {
            return null;
        }
    }

    private static Bitmap? ExtractBestExeBitmap(string exePath)
    {
        // 直接请求大图资源，避免系统先把小图拉伸到 128。保留回退资源的原始尺寸。
        foreach (var size in new[] { SourceIconFiles.MaxPixels, 128, 64 })
        {
            var hIcons = new IntPtr[1];
            var iconIds = new uint[1];
            var extracted = Win32Native.PrivateExtractIcons(exePath, 0, size, size, hIcons, iconIds, 1, 0);
            if (extracted > 0 && hIcons[0] != IntPtr.Zero)
            {
                try
                {
                    using var icon = Icon.FromHandle(hIcons[0]);
                    return icon.ToBitmap();
                }
                finally
                {
                    _ = Win32Native.DestroyIcon(hIcons[0]);
                }
            }
        }

        using var fallback = Icon.ExtractAssociatedIcon(exePath);
        return fallback?.ToBitmap();
    }

    private static Bitmap RenderToCanvas(Bitmap source, int targetSize)
    {
        var canvas = new Bitmap(targetSize, targetSize, PixelFormat.Format32bppArgb);
        using var g = Graphics.FromImage(canvas);
        g.Clear(Color.Transparent);
        g.InterpolationMode = InterpolationMode.HighQualityBicubic;
        g.SmoothingMode = SmoothingMode.HighQuality;
        g.PixelOffsetMode = PixelOffsetMode.HighQuality;
        g.CompositingQuality = CompositingQuality.HighQuality;
        g.DrawImage(source, new Rectangle(0, 0, targetSize, targetSize));
        return canvas;
    }

    public static (string Start, string End) ExtractDominantGradient(Bitmap source)
    {
        const int size = IconPalette.SampleSize;
        using var thumb = RenderToCanvas(source, size);
        var pixels = new Color[size * size];
        for (var y = 0; y < size; y++)
        for (var x = 0; x < size; x++)
            pixels[y * size + x] = thumb.GetPixel(x, y);
        return IconPalette.Gradient(pixels);
    }
}
