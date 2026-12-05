using System.Security.Cryptography;
using PurePaste.Crypto;
using PurePaste.Storage;

namespace PurePaste.Sync;

public sealed class InboundPayloadMaterializer
{
    private readonly string _dataRoot;private readonly Action<SourceAppPayload?,string,string,string,long>? _icon;public InboundPayloadMaterializer(string dataRoot,Action<SourceAppPayload?,string,string,string,long>? icon=null){_dataRoot=dataRoot;_icon=icon;Directory.CreateDirectory(Path.Combine(dataRoot,"content"));}
    public async Task<EventPayload> MaterializeAsync(EventPayload payload,EventRecord record,string sourceKind,CancellationToken ct)
    {
        if(payload is not UpsertItemPayload upsert)return payload;var item=upsert.Item;_icon?.Invoke(item.SourceApp,record.SenderDeviceId,sourceKind,record.SpaceId,record.KeyEpoch);if(item.Blob is not null){var directory=Path.Combine(_dataRoot,"blob-transfers",record.EventId);Directory.CreateDirectory(directory);await File.WriteAllTextAsync(Path.Combine(directory,"inbound.json"),System.Text.Json.JsonSerializer.Serialize(new InboundBlobDescriptor(record.SenderDeviceId,sourceKind,item.Kind,item.Content,item.Blob)),ct);return payload;}if(item.Kind!="image")return payload;var bytes=SyncCrypto.FromBase64Url(item.Content);if(Convert.ToHexStringLower(SHA256.HashData(bytes))!=item.ContentHash)throw new InvalidDataException("inline_image_hash_mismatch");var name=item.Id+"-"+record.SourceRevision+".png";var target=Path.Combine(_dataRoot,"content",name);var temp=target+".tmp";await File.WriteAllBytesAsync(temp,bytes,ct);File.Move(temp,target,true);return new UpsertItemPayload(item with{Content=Path.Combine("content",name)});
    }
}
public sealed record InboundBlobDescriptor(string SenderDeviceId,string SourceKind,string Kind,string DisplayContent,BlobPayload Blob);
