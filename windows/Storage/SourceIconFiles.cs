namespace PurePaste.Storage;

/// <summary>图标文件按内容寻址。只有文件完整落盘后才通知已显示的卡片。</summary>
internal static class SourceIconFiles
{
    internal const int MaxPixels = 256;
    internal static event Action<string>? Published;
    internal static void NotifyPublished(string path) => Published?.Invoke(path);
}
