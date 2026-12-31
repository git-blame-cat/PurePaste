using System.Buffers;
using System.Drawing;
using System.Drawing.Imaging;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using Brush = System.Windows.Media.Brush;
using Color = System.Windows.Media.Color;
using PixelFormat = System.Drawing.Imaging.PixelFormat;
using PurePaste.Storage;
using PurePaste.Views;

namespace PurePaste.Platform;

/// <summary>半分辨率的背景采样。Dock 和预览各自保留原始采样，调整柔焦时无需重新截屏。</summary>
public sealed record CapturedBackdropBuffer(byte[] HalfResBgr32, int Width, int Height, double DpiScaleX);

public static class LiquidGlassBackdrop
{
    // 定点数饱和度系数，358 / 256 ≈ 1.4。
    private const int SaturationScale = 358;

    public static Brush TintBrush(bool dark, bool allowGlass, bool isPopover = false, int tintOpacityPercent = RuntimeSettings.DefaultDockTintOpacity)
    {
        if (!allowGlass)
        {
            return UiHelpers.FrozenBrush(dark
                ? Color.FromArgb(0xF6, 0x1F, 0x20, 0x24)
                : Color.FromArgb(0xF6, 0xF5, 0xF7, 0xFA));
        }
        if (isPopover)
        {
            return UiHelpers.FrozenBrush(dark
                ? Color.FromArgb(0xA6, 0x1C, 0x1D, 0x22)
                : Color.FromArgb(0x8C, 0xFA, 0xFC, 0xFF));
        }
        var alpha = (byte)Math.Round(Math.Clamp(tintOpacityPercent, 0, 90) * 255.0 / 100.0);
        return UiHelpers.FrozenBrush(dark
            ? Color.FromArgb(alpha, 0x1E, 0x1F, 0x24)
            : Color.FromArgb(alpha, 0xFA, 0xFC, 0xFF));
    }

    public static Brush InnerHighlightBrush(bool dark) => UiHelpers.FrozenBrush(dark
        ? Color.FromArgb(0x28, 0xFF, 0xFF, 0xFF)
        : Color.FromArgb(0x96, 0xFF, 0xFF, 0xFF));

    public static Brush OuterRimBrush(bool dark) => UiHelpers.FrozenBrush(dark
        ? Color.FromArgb(0x38, 0xFF, 0xFF, 0xFF)
        : Color.FromArgb(0x1C, 0x00, 0x00, 0x00));

    public static double ShadowOpacity(bool dark) => dark ? 0.48 : 0.16;

    /// <summary>
    /// 等待 WPF 合成器至少提交指定帧数（默认 2 帧）后再揭幕 DWMWA_CLOAK 窗口，
    /// 确保新采样的毛玻璃位图已通过 UpdateLayeredWindow 落到 DWM 表面，并附带安全超时兜底避免永不揭幕。
    /// </summary>
    public static Task WaitForRenderedFramesAsync(Dispatcher dispatcher, int frames = 2, int timeoutMs = 120)
    {
        var tcs = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var remaining = Math.Max(1, frames);
        DispatcherTimer? guard = null;
        EventHandler? onRendering = null;

        void Complete()
        {
            if (onRendering is not null)
            {
                CompositionTarget.Rendering -= onRendering;
                onRendering = null;
            }
            if (guard is not null)
            {
                guard.Stop();
                guard = null;
            }
            tcs.TrySetResult();
        }

        onRendering = (_, _) =>
        {
            if (--remaining <= 0) Complete();
        };
        guard = new DispatcherTimer(DispatcherPriority.Send, dispatcher)
        {
            Interval = TimeSpan.FromMilliseconds(timeoutMs)
        };
        guard.Tick += (_, _) => Complete();

        CompositionTarget.Rendering += onRendering;
        guard.Start();
        return tcs.Task;
    }

    /// <summary>后台静默预热盒式模糊路径的 JIT 编译，消除首次热键呼出时的首次编译开销。</summary>
    public static void WarmupJit()
    {
        var dummy = new CapturedBackdropBuffer(new byte[16 * 16 * 4], 16, 16, 1.0);
        _ = RenderBlurred(dummy, RuntimeSettings.DefaultDockBlurRadius);
    }

    /// <summary>在窗口显示前采集屏幕区域，生成可重复柔焦的半分辨率底图（线程安全，可在后台线程执行）。</summary>
    public static unsafe CapturedBackdropBuffer? CaptureRawHalfRes(
        double dipLeft,
        double dipTop,
        double dipWidth,
        double dipHeight,
        double dpiScaleX,
        double dpiScaleY,
        bool? transparencyAllowed = null)
    {
        if (transparencyAllowed == false || (transparencyAllowed is null && !WindowMaterialService.IsTransparencyAllowed()))
            return null;
        try
        {
            var sx = dpiScaleX > 0 ? dpiScaleX : 1.0;
            var sy = dpiScaleY > 0 ? dpiScaleY : 1.0;
            var px = (int)Math.Round(dipLeft * sx);
            var py = (int)Math.Round(dipTop * sy);
            var pw = Math.Max(4, (int)Math.Round(dipWidth * sx));
            var ph = Math.Max(4, (int)Math.Round(dipHeight * sy));

            using var bmp = new Bitmap(pw, ph, PixelFormat.Format32bppArgb);
            using (var g = Graphics.FromImage(bmp))
            {
                g.CopyFromScreen(px, py, 0, 0, new System.Drawing.Size(pw, ph), CopyPixelOperation.SourceCopy);
            }

            // 2×2 均值降采样，按亮度分量调整饱和度。内层直接步进 8 字节避开每像素越界检查。
            var bw = Math.Max(2, pw / 2);
            var bh = Math.Max(2, ph / 2);
            var raw = new byte[bw * bh * 4];
            var rect = new Rectangle(0, 0, pw, ph);
            var bmpData = bmp.LockBits(rect, ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
            try
            {
                var srcBase = (byte*)bmpData.Scan0;
                var srcStride = bmpData.Stride;
                var lastRow = ph - 1;
                var lastColBytes = (pw - 1) * 4;
                var safeBw = pw / 2;
                fixed (byte* dstBase = raw)
                {
                    for (var y = 0; y < bh; y++)
                    {
                        var y0 = y * 2;
                        var r0 = srcBase + (y0 <= lastRow ? y0 : lastRow) * srcStride;
                        var r1 = srcBase + (y0 + 1 <= lastRow ? y0 + 1 : lastRow) * srcStride;
                        var dstRow = dstBase + y * bw * 4;
                        var x = 0;
                        for (; x < safeBw; x++)
                        {
                            var s0 = x * 8;
                            var s1 = s0 + 4;
                            var d = x * 4;
                            var b = (r0[s0] + r0[s1] + r1[s0] + r1[s1] + 2) >> 2;
                            var g = (r0[s0 + 1] + r0[s1 + 1] + r1[s0 + 1] + r1[s1 + 1] + 2) >> 2;
                            var r = (r0[s0 + 2] + r0[s1 + 2] + r1[s0 + 2] + r1[s1 + 2] + 2) >> 2;
                            var luma = (r * 54 + g * 183 + b * 19) >> 8;
                            dstRow[d] = (byte)Math.Clamp(luma + (((b - luma) * SaturationScale) >> 8), 0, 255);
                            dstRow[d + 1] = (byte)Math.Clamp(luma + (((g - luma) * SaturationScale) >> 8), 0, 255);
                            dstRow[d + 2] = (byte)Math.Clamp(luma + (((r - luma) * SaturationScale) >> 8), 0, 255);
                            dstRow[d + 3] = 0xFF;
                        }
                        for (; x < bw; x++)
                        {
                            var s0 = Math.Min(x * 8, lastColBytes);
                            var s1 = Math.Min(s0 + 4, lastColBytes);
                            var d = x * 4;
                            var b = (r0[s0] + r0[s1] + r1[s0] + r1[s1] + 2) >> 2;
                            var g = (r0[s0 + 1] + r0[s1 + 1] + r1[s0 + 1] + r1[s1 + 1] + 2) >> 2;
                            var r = (r0[s0 + 2] + r0[s1 + 2] + r1[s0 + 2] + r1[s1 + 2] + 2) >> 2;
                            var luma = (r * 54 + g * 183 + b * 19) >> 8;
                            dstRow[d] = (byte)Math.Clamp(luma + (((b - luma) * SaturationScale) >> 8), 0, 255);
                            dstRow[d + 1] = (byte)Math.Clamp(luma + (((g - luma) * SaturationScale) >> 8), 0, 255);
                            dstRow[d + 2] = (byte)Math.Clamp(luma + (((r - luma) * SaturationScale) >> 8), 0, 255);
                            dstRow[d + 3] = 0xFF;
                        }
                    }
                }
            }
            finally
            {
                bmp.UnlockBits(bmpData);
            }

            return new CapturedBackdropBuffer(raw, bw, bh, sx);
        }
        catch
        {
            return null;
        }
    }

    /// <summary>基于已捕获的半分辨率底图按指定柔焦半径（0~40）执行 3 遍高斯等效盒式模糊并输出冻结位图。</summary>
    public static unsafe BitmapSource? RenderBlurred(CapturedBackdropBuffer raw, int blurRadius)
    {
        try
        {
            var bw = raw.Width;
            var bh = raw.Height;
            var byteLen = bw * bh * 4;
            var clampedBlur = Math.Clamp(blurRadius, 0, 40);
            if (clampedBlur <= 0)
            {
                var sharp = BitmapSource.Create(bw, bh, 96.0, 96.0, PixelFormats.Bgr32, null, raw.HalfResBgr32, bw * 4);
                sharp.Freeze();
                return sharp;
            }

            var bufA = ArrayPool<byte>.Shared.Rent(byteLen);
            var bufB = ArrayPool<byte>.Shared.Rent(byteLen);
            var colAcc = ArrayPool<int>.Shared.Rent(bw * 3);
            try
            {
                Buffer.BlockCopy(raw.HalfResBgr32, 0, bufA, 0, byteLen);
                var maxR = Math.Max(1, Math.Min(28, Math.Min(bw, bh) - 1));
                var r = Math.Clamp((int)Math.Round(clampedBlur * 0.45 * raw.DpiScaleX), 1, maxR);
                fixed (byte* pA = bufA)
                fixed (byte* pB = bufB)
                fixed (int* pAcc = colAcc)
                {
                    for (var pass = 0; pass < 3; pass++)
                    {
                        BoxBlurHorizontal(pA, pB, bw, bh, r);
                        BoxBlurVerticalRowMajor(pB, pA, pAcc, bw, bh, r);
                    }
                }

                var result = BitmapSource.Create(bw, bh, 96.0, 96.0, PixelFormats.Bgr32, null, bufA, bw * 4);
                result.Freeze();
                return result;
            }
            finally
            {
                ArrayPool<int>.Shared.Return(colAcc);
                ArrayPool<byte>.Shared.Return(bufA);
                ArrayPool<byte>.Shared.Return(bufB);
            }
        }
        catch
        {
            return null;
        }
    }

    /// <summary>供无需实时调节的弹窗一次完成采样和柔焦。</summary>
    public static BitmapSource? CaptureScreenRegion(
        double dipLeft,
        double dipTop,
        double dipWidth,
        double dipHeight,
        double dpiScaleX,
        double dpiScaleY,
        int blurRadius = RuntimeSettings.DefaultDockBlurRadius)
    {
        var raw = CaptureRawHalfRes(dipLeft, dipTop, dipWidth, dipHeight, dpiScaleX, dpiScaleY);
        return raw is null ? null : RenderBlurred(raw, blurRadius);
    }

    private static unsafe void BoxBlurHorizontal(byte* src, byte* dst, int w, int h, int radius)
    {
        var div = radius * 2 + 1;
        // 定点倒数（2^20 向上取整），在 div∈[3..57]、sum∈[0..255*div] 下与 sum/div 按位完全一致，零除法指令
        var inv = ((1 << 20) + div - 1) / div;
        var wMinus1 = w - 1;
        var stride = w * 4;

        void ProcessRows(nint srcPtr, nint dstPtr, int yStart, int yEnd)
        {
            var s = (byte*)srcPtr;
            var o = (byte*)dstPtr;
            for (var y = yStart; y < yEnd; y++)
            {
                var row = y * stride;
                int sumB = s[row] * (radius + 1);
                int sumG = s[row + 1] * (radius + 1);
                int sumR = s[row + 2] * (radius + 1);

                for (var i = 1; i <= radius; i++)
                {
                    var idx = row + (i <= wMinus1 ? i : wMinus1) * 4;
                    sumB += s[idx];
                    sumG += s[idx + 1];
                    sumR += s[idx + 2];
                }

                for (var x = 0; x < w; x++)
                {
                    var d = row + x * 4;
                    o[d] = (byte)((sumB * inv) >> 20);
                    o[d + 1] = (byte)((sumG * inv) >> 20);
                    o[d + 2] = (byte)((sumR * inv) >> 20);
                    o[d + 3] = 0xFF;

                    var removeX = x - radius;
                    var addX = x + radius + 1;
                    var rIdx = row + (removeX > 0 ? removeX : 0) * 4;
                    var aIdx = row + (addX < wMinus1 ? addX : wMinus1) * 4;
                    sumB += s[aIdx] - s[rIdx];
                    sumG += s[aIdx + 1] - s[rIdx + 1];
                    sumR += s[aIdx + 2] - s[rIdx + 2];
                }
            }
        }

        var srcInt = (nint)src;
        var dstInt = (nint)dst;
        if (w * h >= 180_000 && h >= 64)
        {
            const int strips = 4;
            var step = (h + strips - 1) / strips;
            Parallel.For(0, strips, strip =>
            {
                var y0 = strip * step;
                if (y0 >= h) return;
                var y1 = Math.Min(h, y0 + step);
                ProcessRows(srcInt, dstInt, y0, y1);
            });
        }
        else
        {
            ProcessRows(srcInt, dstInt, 0, h);
        }
    }

    /// <summary>行优先滑窗垂直模糊：用单行 L1 常驻累加器替代按列跨大步长跳读，彻底消除 Cache Miss 与整数除法。</summary>
    private static unsafe void BoxBlurVerticalRowMajor(byte* src, byte* dst, int* acc, int w, int h, int radius)
    {
        var div = radius * 2 + 1;
        var inv = ((1 << 20) + div - 1) / div;
        var stride = w * 4;
        var hMinus1 = h - 1;
        var initWeight = radius + 1;

        // 初始化第 0 行窗口累加和
        for (var x = 0; x < w; x++)
        {
            var p = x * 4;
            var a = x * 3;
            acc[a] = src[p] * initWeight;
            acc[a + 1] = src[p + 1] * initWeight;
            acc[a + 2] = src[p + 2] * initWeight;
        }
        for (var i = 1; i <= radius; i++)
        {
            var row = src + (i <= hMinus1 ? i : hMinus1) * stride;
            for (var x = 0; x < w; x++)
            {
                var p = x * 4;
                var a = x * 3;
                acc[a] += row[p];
                acc[a + 1] += row[p + 1];
                acc[a + 2] += row[p + 2];
            }
        }

        // 逐行顺序流式读写
        for (var y = 0; y < h; y++)
        {
            var dstRow = dst + y * stride;
            var removeY = y - radius;
            var addY = y + radius + 1;
            var remRow = src + (removeY > 0 ? removeY : 0) * stride;
            var addRow = src + (addY < hMinus1 ? addY : hMinus1) * stride;

            for (var x = 0; x < w; x++)
            {
                var p = x * 4;
                var a = x * 3;
                dstRow[p] = (byte)((acc[a] * inv) >> 20);
                dstRow[p + 1] = (byte)((acc[a + 1] * inv) >> 20);
                dstRow[p + 2] = (byte)((acc[a + 2] * inv) >> 20);
                dstRow[p + 3] = 0xFF;

                acc[a] += addRow[p] - remRow[p];
                acc[a + 1] += addRow[p + 1] - remRow[p + 1];
                acc[a + 2] += addRow[p + 2] - remRow[p + 2];
            }
        }
    }
}
