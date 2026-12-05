using System.Text.Json;

namespace PurePaste.Storage;

public sealed record RuntimeSettings(bool LanEnabled=true,bool AutoWriteClipboard=false,string? HubUrl=null,bool CollectSecrets=false,bool RedactSecrets=true,bool SyncSensitive=false,bool IgnorePasswordManagers=true,bool DeleteFavoriteItems=false,bool DeleteFavoriteItemsOnlyInFavoriteGroup=true,long LocalQuotaBytes=2L*1024*1024*1024);
public static class RuntimeSettingsStore
{
    public static RuntimeSettings Load(string root){var path=Path.Combine(root,"settings.json");if(!File.Exists(path))return new();try{return JsonSerializer.Deserialize<RuntimeSettings>(File.ReadAllText(path))??new();}catch{return new();}}
    public static void Save(string root,RuntimeSettings settings){Directory.CreateDirectory(root);var path=Path.Combine(root,"settings.json");var temp=path+".tmp";File.WriteAllText(temp,JsonSerializer.Serialize(settings));File.Move(temp,path,true);}
}
