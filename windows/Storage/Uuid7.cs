namespace PurePaste.Storage;

public static class Uuid7
{
    public static bool IsValid(string value) =>
        value.Length == 36 && value[14] == '7' && Guid.TryParseExact(value, "D", out _);

    public static string NewString() => Guid.CreateVersion7().ToString("D");
}
