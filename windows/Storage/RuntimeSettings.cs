using System.Text.Json;
using System.Text.Json.Serialization;

namespace PurePaste.Storage;

public sealed record RuntimeSettings
{
    public bool OnboardingCompleted { get; init; }
    public bool SyncEnabled { get; init; } = true;
    public bool LanEnabled { get; init; } = true;
    public bool HubEnabled { get; init; }
    public bool AutoWriteClipboard { get; init; } = true;
    public string? HubUrl { get; init; }
    public string? HubTlsSpkiPin { get; init; }
    public bool CollectSecrets { get; init; } = true;
    public bool RedactSecrets { get; init; }
    public bool SyncSensitive { get; init; } = true;
    public bool IgnorePasswordManagers { get; init; } = true;
    public bool DeleteFavoriteItems { get; init; }
    public bool DeleteFavoriteConfirm { get; init; } = true;
    public bool DeleteFavoriteItemsOnlyInFavoriteGroup { get; init; } = true;
    public bool ConfirmDelete { get; init; } = true;
    public bool DeletePinnedItems { get; init; }
    public bool DeletePinnedConfirm { get; init; } = true;
    public long LocalQuotaBytes { get; init; } = 1000L * 1024 * 1024;
    public double QuotaTriggerPercent { get; init; } = 90;
    public double QuotaTargetPercent { get; init; } = 70;
    public int MaxCount { get; init; }
    public int RetentionValue { get; init; }
    public string RetentionUnit { get; init; } = "永久";
    public bool RunAtStartup { get; init; } = true;
    public bool RunAsAdmin { get; init; }
    public bool ShowTrayIcon { get; init; } = true;
    public bool ShowTaskbarIcon { get; init; }
    public string OpenShortcut { get; init; } = "Alt+C";
    public string SettingsShortcut { get; init; } = "Alt+X";
    public bool TakeOverWinV { get; init; }
    public double DockHeight { get; init; } = 340;
    public const int DefaultDockBlurRadius = 8;
    public const int DefaultDockTintOpacity = 7;
    public int DockGlassBlurRadius { get; init; } = DefaultDockBlurRadius;
    public int DockGlassTintOpacity { get; init; } = DefaultDockTintOpacity;
    public const int DefaultPreviewBlurRadius = 14;
    public const int DefaultPreviewTintOpacity = 55;
    public int PreviewGlassBlurRadius { get; init; } = DefaultPreviewBlurRadius;
    public int PreviewGlassTintOpacity { get; init; } = DefaultPreviewTintOpacity;
    public string WindowPosition { get; init; } = "跟随鼠标";
    public bool ScrollToTopOnOpen { get; init; } = true;
    public string SelectRangeOnOpen { get; init; } = "preserve";
    public string SelectCategoryOnOpen { get; init; } = "preserve";
    public string SelectGroupOnOpen { get; init; } = "preserve";
    public bool FocusSearchOnOpen { get; init; }
    public bool ClearSearchOnHide { get; init; } = true;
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
    public bool CopyThenHideWindow { get; init; }
    public bool PastePlain { get; init; }
    public bool PasteFilesAsPath { get; init; }
    public bool HoverPreview { get; init; }
    public int HoverPreviewDelayMs { get; init; } = 500;
    public bool SpacePreview { get; init; } = true;
    public bool ShowOriginalPreview { get; init; } = true;
    public bool AutoFavorite { get; init; }
    public bool UpdateOnReuse { get; init; } = true;
    public string DefaultSort { get; init; } = "最近使用";
    public bool AlwaysShowCardActions { get; init; }
    public int FileCardItemLimit { get; init; } = 3;
    public bool CopySound { get; init; }
    public int AutoUploadMb { get; init; } = 10;
    public int AutoDownloadMb { get; init; } = 100;
    public const string DefaultUpdateManifestUrl = "https://github.com/git-blame-cat/PurePaste/releases/download/updates/windows-update.json";
    public bool AutoCheckUpdates { get; init; } = true;
    public bool AutoDownloadUpdates { get; init; } = true;
    public string UpdateFrequency { get; init; } = "每日";
    public string? SkippedVersion { get; init; }
    public long LastUpdateCheckUnixMs { get; init; }

    [JsonIgnore]
    public bool EffectiveLanEnabled => SyncEnabled && LanEnabled;

    [JsonIgnore]
    public bool EffectiveHubEnabled => SyncEnabled && HubEnabled && !string.IsNullOrWhiteSpace(HubUrl);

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
