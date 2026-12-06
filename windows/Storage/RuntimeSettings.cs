using System.Text.Json;
using System.Text.Json.Serialization;

namespace PurePaste.Storage;

public sealed record RuntimeSettings
{
    public bool OnboardingCompleted { get; init; }
    public bool LanEnabled { get; init; } = true;
    public bool HubEnabled { get; init; }
    public bool AutoWriteClipboard { get; init; }
    public string? HubUrl { get; init; }
    public string? HubTlsSpkiPin { get; init; }
    public bool CollectSecrets { get; init; }
    public bool RedactSecrets { get; init; } = true;
    public bool SyncSensitive { get; init; }
    public bool IgnorePasswordManagers { get; init; } = true;
    public bool DeleteFavoriteItems { get; init; }
    public bool DeleteFavoriteItemsOnlyInFavoriteGroup { get; init; } = true;
    public bool ConfirmDelete { get; init; } = true;
    public bool DeletePinnedItems { get; init; }
    public bool ConfirmDeletePinned { get; init; } = true;
    public long LocalQuotaBytes { get; init; } = 2L * 1024 * 1024 * 1024;
    public double QuotaTriggerPercent { get; init; } = 90;
    public double QuotaTargetPercent { get; init; } = 80;
    public int MaxCount { get; init; }
    public int RetentionValue { get; init; }
    public string RetentionUnit { get; init; } = "永久";
    public int QuotaCheckMinutes { get; init; } = 15;
    public int CleanupIntervalHours { get; init; } = 24;
    public bool RunAtStartup { get; init; }
    public bool RunAsAdmin { get; init; }
    public bool ShowTrayIcon { get; init; } = true;
    public bool ShowTaskbarIcon { get; init; }
    public string OpenShortcut { get; init; } = "Alt+C";
    public string SettingsShortcut { get; init; } = "Alt+X";
    public bool TakeOverWinV { get; init; }
    public double DockHeight { get; init; } = 340;
    public string WindowPosition { get; init; } = "跟随鼠标";
    public bool FocusSearchOnOpen { get; init; } = true;
    public bool ClearSearchOnHide { get; init; } = true;
    public string OpenScope { get; init; } = "保持上次";
    public string OpenCategory { get; init; } = "保持上次";
    public bool CaptureText { get; init; } = true;
    public bool CaptureHtml { get; init; } = true;
    public bool CaptureRtf { get; init; } = true;
    public bool CaptureImage { get; init; } = true;
    public bool CaptureFiles { get; init; } = true;
    public int TextLimitMb { get; init; } = 4;
    public int ImageLimitMb { get; init; } = 100;
    public string[] CaptureOrder { get; init; } = ["文件", "图片", "HTML", "RTF", "纯文本"];
    public string[] IgnoredApplications { get; init; } = [];
    public string ClickAction { get; init; } = "双击粘贴";
    public string MiddleClickAction { get; init; } = "关闭";
    public bool CopyPlain { get; init; }
    public bool CopyThenHideWindow { get; init; } = true;
    public bool PastePlain { get; init; }
    public bool PasteFilesAsPath { get; init; }
    public bool HoverPreview { get; init; } = true;
    public int HoverPreviewDelayMs { get; init; } = 500;
    public bool SpacePreview { get; init; } = true;
    public bool ShowOriginalPreview { get; init; }
    public bool AutoFavorite { get; init; }
    public bool UpdateOnReuse { get; init; } = true;
    public string DefaultSort { get; init; } = "最近使用";
    public bool AlwaysShowCardActions { get; init; }
    public string[] CardActions { get; init; } = ["复制", "粘贴", "纯文本粘贴", "粘贴路径", "复制纯文本", "打开链接", "发邮件", "资源管理器", "备注", "收藏", "置顶", "删除"];
    public int FileCardItemLimit { get; init; } = 3;
    public bool CopySound { get; init; }
    public int AutoUploadMb { get; init; } = 10;
    public int AutoDownloadMb { get; init; } = 100;
    public bool AutoCheckUpdates { get; init; } = true;
    public string UpdateFrequency { get; init; } = "每周";
    public bool ReceivePrerelease { get; init; }
    public string? SkippedVersion { get; init; }
    public string? UpdateManifestUrl { get; init; }

    [JsonExtensionData]
    public Dictionary<string, JsonElement>? ForwardCompatibleValues { get; init; }
}

public static class RuntimeSettingsStore
{
    private static readonly JsonSerializerOptions Options = new() { WriteIndented = true };

    public static RuntimeSettings Load(string root)
    {
        var path = Path.Combine(root, "settings.json");
        if (!File.Exists(path)) return new();
        try { return JsonSerializer.Deserialize<RuntimeSettings>(File.ReadAllText(path), Options) ?? new(); }
        catch { return new(); }
    }

    public static void Save(string root, RuntimeSettings settings)
    {
        Directory.CreateDirectory(root);
        var path = Path.Combine(root, "settings.json");
        var temporary = path + ".tmp";
        File.WriteAllText(temporary, JsonSerializer.Serialize(settings, Options));
        File.Move(temporary, path, true);
    }
}
