using System.Collections.Concurrent;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using PurePaste.Crypto;
using PurePaste.Platform;

namespace PurePaste.Clipboard;

/// <summary>
/// 高清来源应用图标提取与主色渐变计算（1:1 复刻 macOS ClipboardEngine / EcoPaste dominantColor）：
/// 32×32 像素采样 + 12 色相桶加权 + 单色深灰识别 + Apple 渐变协调（L=58% → L=51%）。
/// </summary>
public static class AppIconAccentExtractor
{
    private static readonly (string Start, string End) DefaultGradient = ("#2B8FF7", "#1B80F4");
    private static readonly (string Start, string End) DarkMonochrome = ("#1E293B", "#0F172A");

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

            using var normalized = RenderToCanvas(rawBitmap, 128);
            var (accentStart, accentEnd) = ExtractDominantGradient(normalized);

            using var ms = new MemoryStream();
            normalized.Save(ms, ImageFormat.Png);
            var bytes = ms.ToArray();
            var hash = SyncCrypto.Sha256Hex(bytes);
            var target = Path.Combine(iconRoot, hash + ".png");
            if (!File.Exists(target))
            {
                Directory.CreateDirectory(iconRoot);
                var tmp = target + "." + Guid.NewGuid().ToString("N") + ".tmp";
                File.WriteAllBytes(tmp, bytes);
                File.Move(tmp, target, overwrite: true);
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
        // 优先提取 128×128 / 64×64 高清图标，避免 ExtractAssociatedIcon 仅出 32×32 在高分屏发糊
        foreach (var size in new[] { 128, 64 })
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
        const int sampleSize = 32;
        using var thumb = RenderToCanvas(source, sampleSize);

        var buckets = new (double R, double G, double B, double Weight)[12];
        var totalSampled = 0;
        var totalDarkNeutral = 0;
        var totalColored = 0;

        for (var y = 0; y < sampleSize; y++)
        {
            for (var x = 0; x < sampleSize; x++)
            {
                var px = thumb.GetPixel(x, y);
                if (px.A < 100) continue;
                totalSampled++;

                double r = px.R;
                double g = px.G;
                double b = px.B;
                var maxC = Math.Max(r, Math.Max(g, b));
                var minC = Math.Min(r, Math.Min(g, b));
                var delta = maxC - minC;
                var brightness = (r + g + b) / 3.0;

                if (delta < 22 && brightness < 120)
                    totalDarkNeutral++;

                var (h, s, l) = RgbToHsl(r, g, b);
                if (delta < 25 || s < 15 || l < 12 || l > 92) continue;

                totalColored++;
                var bucketIdx = Math.Clamp((int)Math.Floor(h / 30.0), 0, 11);
                var weight = (s / 100.0) * 2.0 + (delta / 255.0);
                buckets[bucketIdx].R += r * weight;
                buckets[bucketIdx].G += g * weight;
                buckets[bucketIdx].B += b * weight;
                buckets[bucketIdx].Weight += weight;
            }
        }

        if (totalColored < 8 && totalDarkNeutral > totalSampled * 0.1)
            return DarkMonochrome;

        var bestIdx = -1;
        var maxWeight = 0.0;
        for (var i = 0; i < buckets.Length; i++)
        {
            if (buckets[i].Weight > maxWeight)
            {
                maxWeight = buckets[i].Weight;
                bestIdx = i;
            }
        }

        if (bestIdx < 0 || maxWeight <= 0)
            return DefaultGradient;

        var best = buckets[bestIdx];
        return HarmonizeAppleGradient(best.R / best.Weight, best.G / best.Weight, best.B / best.Weight);
    }

    private static (string Start, string End) HarmonizeAppleGradient(double r, double g, double b)
    {
        var (h, s, _) = RgbToHsl(r, g, b);
        s = Math.Clamp(s, 78.0, 95.0);
        if (h is >= 38.0 and <= 65.0)
            h = 36.0;
        return (HslToHex(h, s, 58.0), HslToHex(h, s, 51.0));
    }

    private static (double H, double S, double L) RgbToHsl(double r, double g, double b)
    {
        var rf = r / 255.0;
        var gf = g / 255.0;
        var bf = b / 255.0;
        var maxV = Math.Max(rf, Math.Max(gf, bf));
        var minV = Math.Min(rf, Math.Min(gf, bf));
        var l = (maxV + minV) / 2.0;
        var h = 0.0;
        var s = 0.0;
        if (Math.Abs(maxV - minV) > 1e-9)
        {
            var d = maxV - minV;
            s = l > 0.5 ? d / (2.0 - maxV - minV) : d / (maxV + minV);
            if (Math.Abs(maxV - rf) < 1e-9)
                h = (gf - bf) / d + (gf < bf ? 6.0 : 0.0);
            else if (Math.Abs(maxV - gf) < 1e-9)
                h = (bf - rf) / d + 2.0;
            else
                h = (rf - gf) / d + 4.0;
            h /= 6.0;
        }
        return (h * 360.0, s * 100.0, l * 100.0);
    }

    private static string HslToHex(double h, double s, double l)
    {
        var sf = s / 100.0;
        var lf = l / 100.0;
        var c = (1.0 - Math.Abs(2.0 * lf - 1.0)) * sf;
        var x = c * (1.0 - Math.Abs((h / 60.0) % 2.0 - 1.0));
        var m = lf - c / 2.0;
        var (r1, g1, b1) = h switch
        {
            < 60 => (c, x, 0.0),
            < 120 => (x, c, 0.0),
            < 180 => (0.0, c, x),
            < 240 => (0.0, x, c),
            < 300 => (x, 0.0, c),
            _ => (c, 0.0, x)
        };
        var ri = Math.Clamp((int)Math.Round((r1 + m) * 255.0), 0, 255);
        var gi = Math.Clamp((int)Math.Round((g1 + m) * 255.0), 0, 255);
        var bi = Math.Clamp((int)Math.Round((b1 + m) * 255.0), 0, 255);
        return $"#{ri:X2}{gi:X2}{bi:X2}";
    }
}
