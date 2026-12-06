using System.Text.RegularExpressions;

namespace PurePaste.Clipboard;

public sealed record ClipboardPolicy(
    bool IgnorePasswordManagers = true,
    bool IgnoreSystemSensitiveMarkers = true,
    bool MaskSensitiveItems = true,
    bool SyncSensitiveItems = false,
    bool DeleteFavoriteItems = false,
    bool DeleteFavoriteItemsOnlyInFavoriteGroup = true,
    bool CaptureText = true,
    bool CaptureHtml = true,
    bool CaptureRtf = true,
    bool CaptureImage = true,
    bool CaptureFiles = true,
    int TextLimitMb = 4,
    int ImageLimitMb = 100,
    IReadOnlyList<string>? CaptureOrder = null,
    IReadOnlyList<string>? IgnoredApplications = null);

public static partial class SensitiveContentClassifier
{
    private static readonly HashSet<string> PasswordManagers = new(StringComparer.OrdinalIgnoreCase)
    {
        "1password.exe", "keepass.exe", "keepassxc.exe", "bitwarden.exe",
        "dashlane.exe", "lastpass.exe", "protonpass.exe", "enpass.exe"
    };

    public static bool IsPasswordManager(string? executablePath) =>
        executablePath is not null && PasswordManagers.Contains(Path.GetFileName(executablePath));

    public static bool IsSensitiveText(string text)
    {
        if (string.IsNullOrWhiteSpace(text)) return false;
        return PrivateKey().IsMatch(text)
            || ProviderPrefix().IsMatch(text)
            || AwsKey().IsMatch(text)
            || Jwt().IsMatch(text)
            || ExplicitLabel().IsMatch(text);
    }

    public static string? ClassifyTextSubKind(string text)
    {
        var trimmed = text.Trim();
        if (trimmed.Length == 0 || trimmed.Contains('\n') || trimmed.Contains('\r')) return null;

        if (ColorRegex().IsMatch(trimmed)) return "color";
        if (EmailRegex().IsMatch(trimmed)) return "email";
        if (UrlRegex().IsMatch(trimmed)) return "url";
        if (WindowsPathRegex().IsMatch(trimmed)) return "path";
        return null;
    }

    [GeneratedRegex("-----BEGIN (?:[A-Z0-9 ]+ )?PRIVATE KEY-----", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant)]
    private static partial Regex PrivateKey();

    [GeneratedRegex(@"\b(?:gh[pousr]_[A-Za-z0-9_]{36,}|github_pat_[A-Za-z0-9_]{40,}|sk-[A-Za-z0-9_-]{32,}|sk-proj-[A-Za-z0-9_-]{32,}|xox[baprs]-[A-Za-z0-9-]{20,}|(?:api|access|refresh|secret)[_-]?token_[A-Za-z0-9_-]{24,})\b", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant)]
    private static partial Regex ProviderPrefix();

    [GeneratedRegex(@"\b(?:AKIA|ASIA)[A-Z0-9]{16}\b", RegexOptions.CultureInvariant)]
    private static partial Regex AwsKey();

    [GeneratedRegex(@"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\b", RegexOptions.CultureInvariant)]
    private static partial Regex Jwt();

    [GeneratedRegex("""(?i)\b(?:api[_-]?key|secret[_-]?key|client[_-]?secret|access[_-]?token|refresh[_-]?token|auth[_-]?token|bearer)\b\s*['"]?\s*[:=]\s*['"]?[A-Za-z0-9][A-Za-z0-9._~+/=-]{23,}['"]?""", RegexOptions.CultureInvariant)]
    private static partial Regex ExplicitLabel();

    [GeneratedRegex(@"^(?:#(?:[0-9a-fA-F]{3}|[0-9a-fA-F]{6}|[0-9a-fA-F]{8})|rgba?\(\s*\d{1,3}\s*,\s*\d{1,3}\s*,\s*\d{1,3}(?:\s*,\s*(?:0|1|0?\.\d+))?\s*\))$", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant)]
    private static partial Regex ColorRegex();

    [GeneratedRegex(@"^[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}$", RegexOptions.CultureInvariant)]
    private static partial Regex EmailRegex();

    [GeneratedRegex(@"^(?:https?://\S+|www\.[A-Za-z0-9\-]+\.[A-Za-z]{2,}\S*)$", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant)]
    private static partial Regex UrlRegex();

    [GeneratedRegex(@"^(?:[A-Za-z]:\\[^<>:""|?*]+|\\\\[^\\/:*?""<>|]+\\[^\\/:*?""<>|]+.*)$", RegexOptions.CultureInvariant)]
    private static partial Regex WindowsPathRegex();
}
