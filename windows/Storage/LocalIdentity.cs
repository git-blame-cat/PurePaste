using System.Text.Json;

namespace PurePaste.Storage;

public sealed class LocalIdentity
{
    private volatile string _deviceName;

    public LocalIdentity(string deviceId, string deviceName)
    {
        DeviceId = deviceId;
        _deviceName = string.IsNullOrWhiteSpace(deviceName) ? Environment.MachineName : deviceName.Trim();
    }

    public string DeviceId { get; }

    public string DeviceName
    {
        get => _deviceName;
        set => _deviceName = string.IsNullOrWhiteSpace(value) ? Environment.MachineName : value.Trim();
    }
}

public static class LocalIdentityStore
{
    public static LocalIdentity LoadOrCreate(string root)
    {
        var path = Path.Combine(root, "identity.json");
        if (File.Exists(path))
        {
            var found = JsonSerializer.Deserialize<LocalIdentity>(File.ReadAllText(path));
            if (found is not null && Guid.TryParseExact(found.DeviceId, "D", out _)) return found;
        }
        var value = new LocalIdentity(Guid.NewGuid().ToString("D"), Environment.MachineName);
        Save(root, value);
        return value;
    }

    public static void Save(string root, LocalIdentity value)
    {
        Directory.CreateDirectory(root);
        var path = Path.Combine(root, "identity.json");
        var temp = path + ".tmp";
        File.WriteAllText(temp, JsonSerializer.Serialize(value));
        File.Move(temp, path, true);
    }
}
