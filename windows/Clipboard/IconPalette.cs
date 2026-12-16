using System.Drawing;

namespace PurePaste.Clipboard;

/// <summary>从原图的非预乘像素取色，按色相分组并加权生成顶栏渐变。</summary>
internal static class IconPalette
{
    internal const int SampleSize = 32;
    private static readonly (string Start, string End) DefaultGradient = ("#2B8FF7", "#1B80F4");
    private static readonly (string Start, string End) DarkMonochrome = ("#1E293B", "#0F172A");

    internal static (string Start, string End) Gradient(Color[] pixels)
    {
        var buckets = new (double R, double G, double B, double Weight)[12];
        var totalSampled = 0;
        var totalDarkNeutral = 0;
        var totalColored = 0;

        foreach (var px in pixels)
        {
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
        if (maxV != minV)
        {
            var d = maxV - minV;
            s = l > 0.5 ? d / (2.0 - maxV - minV) : d / (maxV + minV);
            if (maxV == rf)
                h = (gf - bf) / d + (gf < bf ? 6.0 : 0.0);
            else if (maxV == gf)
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
        var ri = Math.Clamp((int)Math.Round((r1 + m) * 255.0, MidpointRounding.AwayFromZero), 0, 255);
        var gi = Math.Clamp((int)Math.Round((g1 + m) * 255.0, MidpointRounding.AwayFromZero), 0, 255);
        var bi = Math.Clamp((int)Math.Round((b1 + m) * 255.0, MidpointRounding.AwayFromZero), 0, 255);
        return $"#{ri:X2}{gi:X2}{bi:X2}";
    }
}
