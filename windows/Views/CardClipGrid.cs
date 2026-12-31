using System.Windows;
using System.Windows.Controls;

namespace PurePaste.Views;

/// <summary>按整个卡片的实际尺寸统一裁切连续圆角，避免顶栏和内容区各自取整产生毛边。</summary>
public sealed class CardClipGrid : Grid
{
    protected override void OnRenderSizeChanged(SizeChangedInfo sizeInfo)
    {
        base.OnRenderSizeChanged(sizeInfo);
        Clip = UiHelpers.ContinuousRect(RenderSize, DockCardAppearance.CornerRadius);
    }
}
