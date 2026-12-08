using System.Drawing;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using Brush = System.Windows.Media.Brush;
using Color = System.Windows.Media.Color;
using PurePaste.Views;

namespace PurePaste.Platform;

/// <summary>
/// Win10 / Win11 统一 macOS Liquid Glass 质感参数与桌面背景采样器：
/// - 供 Dock 主底栏（22px 矢量大圆角）与气泡浮窗（18px 大圆角 + 一体化 45° 箭头）共享同一套玻璃参数；
/// - 原分辨率采样直喂 GPU Quality 高斯模糊（配合 BitmapCache 与 HideDock 释放，兼顾极致细腻与后台零内存驻留）。
/// </summary>
public static class LiquidGlassBackdrop
{
    public const double BlurRadius = 52.0;

    public static Brush TintBrush(bool dark, bool allowGlass) => UiHelpers.FrozenBrush((dark, allowGlass) switch
    {
        (false, true) => Color.FromArgb(0x28, 0xFA, 0xFC, 0xFF),
        (true, true) => Color.FromArgb(0x62, 0x1E, 0x1F, 0x24),
        (false, false) => Color.FromArgb(0xF6, 0xF5, 0xF7, 0xFA),
        (true, false) => Color.FromArgb(0xF6, 0x1F, 0x20, 0x24),
    });

    public static Brush InnerHighlightBrush(bool dark) => UiHelpers.FrozenBrush(dark
        ? Color.FromArgb(0x28, 0xFF, 0xFF, 0xFF)
        : Color.FromArgb(0x96, 0xFF, 0xFF, 0xFF));

    public static Brush OuterRimBrush(bool dark) => UiHelpers.FrozenBrush(dark
        ? Color.FromArgb(0x38, 0xFF, 0xFF, 0xFF)
        : Color.FromArgb(0x28, 0x00, 0x00, 0x00));

    public static double ShadowOpacity(bool dark) => dark ? 0.50 : 0.20;

    /// <summary>在窗口弹出前按原分辨率捕获目标屏幕区域，供 GPU 高质量高斯模糊消费。</summary>
    public static BitmapSource? CaptureScreenRegion(
        double dipLeft,
        double dipTop,
        double dipWidth,
        double dipHeight,
        double dpiScaleX,
        double dpiScaleY)
    {
        if (!WindowMaterialService.IsTransparencyAllowed()) return null;
        try
        {
            var sx = dpiScaleX > 0 ? dpiScaleX : 1.0;
            var sy = dpiScaleY > 0 ? dpiScaleY : 1.0;
            var px = (int)Math.Round(dipLeft * sx);
            var py = (int)Math.Round(dipTop * sy);
            var pw = Math.Max(4, (int)Math.Round(dipWidth * sx));
            var ph = Math.Max(4, (int)Math.Round(dipHeight * sy));

            using var bmp = new Bitmap(pw, ph, System.Drawing.Imaging.PixelFormat.Format32bppPArgb);
            using (var g = Graphics.FromImage(bmp))
            {
                g.CopyFromScreen(px, py, 0, 0, new System.Drawing.Size(pw, ph), CopyPixelOperation.SourceCopy);
            }

            var hBitmap = bmp.GetHbitmap();
            try
            {
                var src = Imaging.CreateBitmapSourceFromHBitmap(
                    hBitmap,
                    IntPtr.Zero,
                    Int32Rect.Empty,
                    BitmapSizeOptions.FromEmptyOptions());
                src.Freeze();
                return src;
            }
            finally
            {
                Win32Native.DeleteObject(hBitmap);
            }
        }
        catch
        {
            return null;
        }
    }
}
