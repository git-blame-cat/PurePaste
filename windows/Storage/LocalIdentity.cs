using System.Text.Json;

namespace PurePaste.Storage;

public sealed record LocalIdentity(string DeviceId,string DeviceName);

public static class LocalIdentityStore
{
    public static LocalIdentity LoadOrCreate(string root)
    {
        var path=Path.Combine(root,"identity.json");
        if(File.Exists(path))
        {
            var found=JsonSerializer.Deserialize<LocalIdentity>(File.ReadAllText(path));
            if(found is not null && Guid.TryParseExact(found.DeviceId,"D",out _))return found;
        }
        var value=new LocalIdentity(Guid.NewGuid().ToString("D"),Environment.MachineName);
        var temp=path+".tmp";File.WriteAllText(temp,JsonSerializer.Serialize(value));File.Move(temp,path,true);return value;
    }
}
