using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using PurePaste.Crypto;
using PurePaste.Storage;

namespace PurePaste.Sync;

public sealed record DecodedEvent(EventRecord Record,EventPayload Payload);

public static class EventEnvelopeFactory
{
    private static readonly HashSet<string> Operations=["upsert_item","update_meta","delete_item","upsert_group","delete_group"];

    public static PendingOutboxEvent Create(EventPayload payload,string opType,string syncKey,string sourceRevision,string createdAt,SyncState state,string deviceId,long senderSeq,ReadOnlySpan<byte> encKey,IReadOnlyList<string> targets)
    {
        if(string.IsNullOrEmpty(state.SpaceId)||state.KeyEpoch<1)throw new InvalidOperationException("同步空间未配置");payload=NormalizeSourceAppAccents(payload);var eventId=Uuid7.NewString();try{ValidatePayload(payload,opType,syncKey,sourceRevision);}catch(InvalidDataException ex)when(ex.Message is "event_field_too_large" or "inline_image_too_large"){throw new EventPreparationException(ex.Message);}
        var plaintext=JsonSerializer.SerializeToUtf8Bytes(payload,payload.GetType());if(plaintext.Length>SyncCrypto.MaxEventPlaintextBytes)throw new EventPreparationException("event_plaintext_too_large");var prepared=payload is UpsertItemPayload{Item.Kind:"image" or "files"}?(Payload:plaintext,Flags:(byte)0):SyncCrypto.PrepareCompressiblePayload(plaintext);
        var aad=new EventAad(state.SpaceId,state.KeyEpoch,eventId,syncKey,opType,deviceId,senderSeq,sourceRevision,createdAt);var envelope=SyncCrypto.SealEnvelope(prepared.Payload,encKey,SyncCrypto.EventAadBytes(aad,prepared.Flags),prepared.Flags);
        return new PendingOutboxEvent(eventId,state.SpaceId,state.KeyEpoch,deviceId,opType,opType=="upsert_item"?"realtime":"meta",envelope,Convert.ToHexStringLower(SHA256.HashData(envelope)),targets,sourceRevision);
    }

    public static EventRecord ToRecord(PendingDelivery value,string senderDeviceId)=>new(2,1,value.EventId,value.SpaceId,value.KeyEpoch,senderDeviceId,value.SenderSeq,value.SyncKey,value.OpType,value.SourceRevision,value.CreatedAt,SyncCrypto.Base64Url(value.Envelope),value.EnvelopeSha256);

    public static DecodedEvent Decrypt(EventRecord record,ReadOnlySpan<byte> encKey,string? authenticatedDeviceId=null,string? authenticatedSpaceId=null,long? authenticatedEpoch=null)
    {
        var envelope=ValidateRecord(record,authenticatedDeviceId,authenticatedSpaceId,authenticatedEpoch);var aad=new EventAad(record.SpaceId,record.KeyEpoch,record.EventId,record.SyncKey,record.OpType,record.SenderDeviceId,record.SenderSeq,record.SourceRevision,record.CreatedAt);
        var opened=SyncCrypto.OpenEnvelope(envelope,encKey,flags=>SyncCrypto.EventAadBytes(aad,flags));EventPayload payload;
        using(var document=JsonDocument.Parse(opened.Plaintext,new JsonDocumentOptions{MaxDepth=32}))
        {
            var root=document.RootElement;if(root.ValueKind!=JsonValueKind.Object||!root.TryGetProperty("payload_version",out var version)||version.ValueKind!=JsonValueKind.Number||version.GetInt32()!=2)throw new InvalidDataException("invalid_event_payload");
            payload=record.OpType switch
            {
                "upsert_item"=>DeserializeUpsert(root),
                "update_meta"=>DeserializeUpdateMeta(root),
                "delete_item"=>DeserializeExact<DeleteItemPayload>(root,["payload_version","updated_by_device_id","meta_updated_at","deleted_at"]),
                "upsert_group"=>DeserializeUpsertGroup(root),
                "delete_group"=>DeserializeDeleteGroup(root),
                _=>throw new InvalidDataException("invalid_event_record")
            };
        }
        payload=NormalizeSourceAppAccents(payload);ValidatePayload(payload,record.OpType,record.SyncKey,record.SourceRevision);return new DecodedEvent(record,payload);
    }

    public static byte[] ValidateRecord(EventRecord r,string? authenticatedDeviceId=null,string? authenticatedSpaceId=null,long? authenticatedEpoch=null)
    {
        if(r.ProtocolVersion!=2||r.CryptoProfile!=1||r.KeyEpoch is <1 or >int.MaxValue||r.SenderSeq<1||!Operations.Contains(r.OpType))throw new InvalidDataException("invalid_event_record");
        RequireUuid(r.EventId,7);RequireUuid(r.SpaceId,4,7);RequireUuid(r.SenderDeviceId,4);RequireUuid(r.SyncKey,4,7);RequireUuid(r.SourceRevision,7);Rfc3339Milliseconds.Require(r.CreatedAt);
        if(authenticatedDeviceId is not null&&!string.Equals(authenticatedDeviceId,r.SenderDeviceId,StringComparison.Ordinal))throw new InvalidDataException("sender_identity_mismatch");if(authenticatedSpaceId is not null&&authenticatedSpaceId!=r.SpaceId)throw new InvalidDataException("space_mismatch");if(authenticatedEpoch is not null&&authenticatedEpoch!=r.KeyEpoch)throw new InvalidDataException("key_epoch_mismatch");
        if(r.Envelope.Length is <40 or >1_398_142||r.EnvelopeSha256.Length!=64||r.EnvelopeSha256.Any(c=>!(c is >= '0' and <= '9' or >= 'a' and <= 'f')))throw new InvalidDataException("invalid_event_record");byte[] envelope;try{envelope=SyncCrypto.FromBase64Url(r.Envelope);}catch{throw new InvalidDataException("invalid_event_record");}if(envelope.Length is <30 or >1_048_606||!CryptographicOperations.FixedTimeEquals(SHA256.HashData(envelope),Convert.FromHexString(r.EnvelopeSha256)))throw new InvalidDataException("envelope_hash_mismatch");if(JsonSerializer.SerializeToUtf8Bytes(r).Length>1_500_000)throw new InvalidDataException("event_record_too_large");return envelope;
    }

    public static void ValidatePayload(EventPayload payload,string opType,string syncKey,string sourceRevision)
    {
        if(payload.PayloadVersion!=2)throw new InvalidDataException("invalid_event_payload");RequireUuid(sourceRevision,7);
        switch(payload)
        {
            case UpsertItemPayload upsert when opType=="upsert_item"&&upsert.Item is not null:ValidateItem(upsert.Item,syncKey);break;
            case UpdateMetaPayload meta when opType=="update_meta":RequireUuid(meta.UpdatedByDeviceId,4);Rfc3339Milliseconds.Require(meta.MetaUpdatedAt);ValidateMetaChanges(meta.Changes);break;
            case LegacyUpdateMetaPayload meta when opType=="update_meta":RequireUuid(meta.UpdatedByDeviceId,4);Rfc3339Milliseconds.Require(meta.MetaUpdatedAt);ValidateLegacyMetaChanges(meta.Changes);break;
            case DeleteItemPayload deleted when opType=="delete_item":RequireUuid(deleted.UpdatedByDeviceId,4);if(Rfc3339Milliseconds.Require(deleted.MetaUpdatedAt)!=Rfc3339Milliseconds.Require(deleted.DeletedAt))throw new InvalidDataException("invalid_event_payload");break;
            case UpsertGroupPayload group when opType=="upsert_group"&&group.Group is not null:if(group.Group.Id!=syncKey)throw new InvalidDataException("payload_outer_mismatch");if(group.DeletedAt is not null||group.Group.DeletedAt is not null)throw new InvalidDataException("invalid_event_payload");RequireUuid(group.Group.Id,4,7);Rfc3339Milliseconds.Require(group.Group.CreatedAt);Rfc3339Milliseconds.Require(group.Group.UpdatedAt);break;
            case DeleteGroupPayload groupDelete when opType=="delete_group":ValidateGroupTombstone(groupDelete,syncKey);break;
            case LegacyDeleteGroupPayload groupDelete when opType=="delete_group":RequireUuid(syncKey,4,7);RequireUuid(groupDelete.UpdatedByDeviceId,4);if(Rfc3339Milliseconds.Require(groupDelete.MetaUpdatedAt)!=Rfc3339Milliseconds.Require(groupDelete.DeletedAt))throw new InvalidDataException("invalid_event_payload");break;
            default:throw new InvalidDataException("invalid_event_payload");
        }
    }

    private static void ValidateItem(ItemPayload item,string syncKey)
    {
        if(item.Id!=syncKey)throw new InvalidDataException("payload_outer_mismatch");RequireUuid(item.Id,4,7);RequireUuid(item.ContentDeviceId,4);RequireUuid(item.UpdatedByDeviceId,4);if(item.Kind is not("text" or "image" or "files")||item.Platform is not("macos" or "windows" or "android"))throw new InvalidDataException("invalid_event_payload");
        Rfc3339Milliseconds.Require(item.CreatedAt);Rfc3339Milliseconds.Require(item.UpdatedAt);Rfc3339Milliseconds.Require(item.MetaUpdatedAt);if(item.DeletedAt is not null)Rfc3339Milliseconds.Require(item.DeletedAt);RequireLowerHex(item.ContentHash,64);
        if(item.SourceApp is{} sourceApp&&(!IsHexColor(sourceApp.AccentStart)||!IsHexColor(sourceApp.AccentEnd)))throw new InvalidDataException("invalid_event_payload");
        if(item.TextCharCount<0||item.Kind!="text"&&item.TextCharCount!=0||item.SizeBytes<0)throw new InvalidDataException("invalid_event_payload");
        if(item.Kind=="text")
        {
            if(item.SubKind is "html" or "rtf"){if(string.IsNullOrEmpty(item.RichContent))throw new InvalidDataException("invalid_event_payload");}else if(item.RichContent is not null)throw new InvalidDataException("invalid_event_payload");if(ByteCount(item.Content)>524288||ByteCount(item.SearchText)>524288||ByteCount(item.RichContent)>524288||ByteCount(item.Note)>524288)throw new InvalidDataException("event_field_too_large");if(item.Blob is not null)throw new InvalidDataException("invalid_event_payload");
        }
        else if(item.Kind=="image"&&item.Blob is null){byte[] bytes;try{bytes=SyncCrypto.FromBase64Url(item.Content);}catch{throw new InvalidDataException("invalid_inline_image");}if(bytes.Length>524288)throw new InvalidDataException("inline_image_too_large");}
        else
        {
            if(item.Blob is null)throw new InvalidDataException("blob_manifest_required");ValidateBlob(item.Blob);EnsurePortableDisplayContent(item.Content);EnsurePortableText(item.SearchText);
        }
    }

    private static void ValidateBlob(BlobPayload blob){RequireLowerHex(blob.BlobId,64);RequireLowerHex(blob.PlaintextSha256Hex,64);if(blob.PlaintextBytes<0||blob.ChunkSize!=BlobStore.ChunkPlaintextBytes||blob.ChunkCount<1)throw new InvalidDataException("invalid_blob_manifest");var expectedChunks=Math.Max(1,blob.PlaintextBytes/BlobStore.ChunkPlaintextBytes+(blob.PlaintextBytes%BlobStore.ChunkPlaintextBytes==0?0:1));if(expectedChunks>int.MaxValue||expectedChunks!=blob.ChunkCount)throw new InvalidDataException("invalid_blob_manifest");}
    private static EventPayload NormalizeSourceAppAccents(EventPayload payload)=>payload is UpsertItemPayload{Item.SourceApp:{} sourceApp} upsert?new UpsertItemPayload(upsert.Item with{SourceApp=NormalizeSourceAppAccents(sourceApp)}):payload;
    internal static SourceAppPayload NormalizeSourceAppAccents(SourceAppPayload sourceApp)=>sourceApp with{AccentStart=IsHexColor(sourceApp.AccentStart)?sourceApp.AccentStart:"#5B8DEF",AccentEnd=IsHexColor(sourceApp.AccentEnd)?sourceApp.AccentEnd:"#3D6CE0"};
    private static bool IsHexColor(string? value)=>value is{Length:7}&&value[0]=='#'&&value[1..].All(Uri.IsHexDigit);
    private static void ValidateMetaChanges(IReadOnlyDictionary<string,JsonElement> changes){if(changes.Count==0||changes.Keys.Any(k=>k is not("group_id" or "is_favorite" or "is_pinned" or "is_sensitive" or "note")))throw new InvalidDataException("invalid_event_payload");foreach(var change in changes)switch(change.Key){case"group_id":if(change.Value.ValueKind==JsonValueKind.Null)break;if(change.Value.ValueKind!=JsonValueKind.String)throw new InvalidDataException("invalid_event_payload");RequireUuid(change.Value.GetString()!,4,7);break;case"is_favorite":case"is_pinned":case"is_sensitive":if(change.Value.ValueKind is not(JsonValueKind.True or JsonValueKind.False))throw new InvalidDataException("invalid_event_payload");break;case"note":if(change.Value.ValueKind==JsonValueKind.Null)break;if(change.Value.ValueKind!=JsonValueKind.String||ByteCount(change.Value.GetString())>524288)throw new InvalidDataException("event_field_too_large");break;}}
    private static void ValidateLegacyMetaChanges(IReadOnlyDictionary<string,JsonElement> changes){if(changes.Count==0||!changes.ContainsKey("use_count")||changes.Keys.Any(k=>k is not("group_id" or "is_favorite" or "is_pinned" or "note" or "use_count")))throw new InvalidDataException("invalid_event_payload");foreach(var change in changes)switch(change.Key){case"group_id":if(change.Value.ValueKind==JsonValueKind.Null)break;if(change.Value.ValueKind!=JsonValueKind.String)throw new InvalidDataException("invalid_event_payload");RequireUuid(change.Value.GetString()!,4,7);break;case"is_favorite":case"is_pinned":if(change.Value.ValueKind is not(JsonValueKind.True or JsonValueKind.False))throw new InvalidDataException("invalid_event_payload");break;case"note":if(change.Value.ValueKind==JsonValueKind.Null)break;if(change.Value.ValueKind!=JsonValueKind.String||ByteCount(change.Value.GetString())>524288)throw new InvalidDataException("event_field_too_large");break;case"use_count":if(change.Value.ValueKind!=JsonValueKind.Number||!change.Value.TryGetInt32(out var count)||count<0)throw new InvalidDataException("invalid_event_payload");break;}}
    private static void ValidateGroupTombstone(DeleteGroupPayload payload,string syncKey){if(payload.Group is not{} group||group.Id!=syncKey||group.DeletedAt is null||group.DeletedAt!=payload.DeletedAt||group.UpdatedAt!=payload.DeletedAt)throw new InvalidDataException("payload_outer_mismatch");RequireUuid(group.Id,4,7);Rfc3339Milliseconds.Require(group.CreatedAt);Rfc3339Milliseconds.Require(group.UpdatedAt);Rfc3339Milliseconds.Require(payload.DeletedAt);}
    private static void EnsurePortableDisplayContent(string content){if(Path.IsPathRooted(content)||content.Contains(":\\",StringComparison.Ordinal)||content.Contains("file://",StringComparison.OrdinalIgnoreCase))throw new InvalidDataException("absolute_path_not_allowed");try{var names=JsonSerializer.Deserialize<string[]>(content);if(names is not null&&names.Any(n=>Path.IsPathRooted(n)||n.Contains("..")||n.Contains('/')||n.Contains('\\')))throw new InvalidDataException("absolute_path_not_allowed");}catch(JsonException){}}
    private static void EnsurePortableText(string? value){if(value is null)return;foreach(var line in value.Split('\n'))if(Path.IsPathRooted(line)||line.Contains(":\\",StringComparison.Ordinal)||line.Contains("file://",StringComparison.OrdinalIgnoreCase)||line.StartsWith("\\\\",StringComparison.Ordinal))throw new InvalidDataException("absolute_path_not_allowed");}
    private static UpsertItemPayload DeserializeUpsert(JsonElement root)
    {
        RequireAllowedProperties(root,["payload_version","item"]);
        if(!root.TryGetProperty("item",out var item)||item.ValueKind!=JsonValueKind.Object||!item.TryGetProperty("text_char_count",out var count)||!item.TryGetProperty("size_bytes",out var size))throw new InvalidDataException("invalid_event_payload");
        var kind=RequireStringProperty(item,"kind");var content=RequireStringProperty(item,"content");var normalizeCount=count.ValueKind==JsonValueKind.Null;var normalizeSize=size.ValueKind==JsonValueKind.Null;
        if(!normalizeCount&&(count.ValueKind!=JsonValueKind.Number||!count.TryGetInt32(out var countValue)||countValue<0))throw new InvalidDataException("invalid_event_payload");
        if(!normalizeSize&&(size.ValueKind!=JsonValueKind.Number||!size.TryGetInt64(out var sizeValue)||sizeValue<0))throw new InvalidDataException("invalid_event_payload");
        if(item.TryGetProperty("blob",out var blob)&&blob.ValueKind!=JsonValueKind.Null&&
           (blob.ValueKind!=JsonValueKind.Object||blob.EnumerateObject().Any(property=>property.Name is not("blob_id" or "plaintext_sha256_hex" or "plaintext_bytes" or "chunk_size" or "chunk_count" or "is_zip"))))throw new InvalidDataException("invalid_blob_manifest");
        if(!normalizeCount&&!normalizeSize)return DeserializeExact<UpsertItemPayload>(root,["payload_version","item"]);
        var normalized=JsonNode.Parse(root.GetRawText())?.AsObject()??throw new InvalidDataException("invalid_event_payload");var normalizedItem=normalized["item"]?.AsObject()??throw new InvalidDataException("invalid_event_payload");
        if(normalizeCount)normalizedItem["text_char_count"]=kind=="text"?content.EnumerateRunes().Count():0;
        if(normalizeSize)normalizedItem["size_bytes"]=LegacySizeBytes(item,kind,content);
        try{return normalized.Deserialize<UpsertItemPayload>()??throw new InvalidDataException("invalid_event_payload");}catch(JsonException){throw new InvalidDataException("invalid_event_payload");}
    }
    private static EventPayload DeserializeUpdateMeta(JsonElement root)
    {
        var payload=DeserializeExact<UpdateMetaPayload>(root,["payload_version","updated_by_device_id","meta_updated_at","changes"]);
        return payload.Changes.ContainsKey("use_count")?new LegacyUpdateMetaPayload(payload.UpdatedByDeviceId,payload.MetaUpdatedAt,payload.Changes):payload;
    }
    private static UpsertGroupPayload DeserializeUpsertGroup(JsonElement root)
    {
        RequireAllowedProperties(root,["payload_version","group","deleted_at"]);RequireOptionalNull(root,"deleted_at");
        if(!root.TryGetProperty("group",out var group)||group.ValueKind!=JsonValueKind.Object)throw new InvalidDataException("invalid_event_payload");RequireAllowedProperties(group,["id","name","icon","is_hidden","sort_order","created_at","updated_at","deleted_at"]);RequireOptionalNull(group,"deleted_at");
        return DeserializeExact<UpsertGroupPayload>(root,["payload_version","group","deleted_at"]);
    }
    private static EventPayload DeserializeDeleteGroup(JsonElement root)
    {
        var names=root.EnumerateObject().Select(property=>property.Name).ToHashSet(StringComparer.Ordinal);
        if(names.SetEquals(["payload_version","group","deleted_at"]))
        {
            if(!root.TryGetProperty("group",out var group)||group.ValueKind!=JsonValueKind.Object)throw new InvalidDataException("invalid_event_payload");RequireAllowedProperties(group,["id","name","icon","is_hidden","sort_order","created_at","updated_at","deleted_at"]);
            return DeserializeExact<DeleteGroupPayload>(root,["payload_version","group","deleted_at"]);
        }
        if(!names.SetEquals(["payload_version","updated_by_device_id","meta_updated_at","deleted_at"]))throw new InvalidDataException("invalid_event_payload");
        return new LegacyDeleteGroupPayload(RequireStringProperty(root,"updated_by_device_id"),RequireStringProperty(root,"meta_updated_at"),RequireStringProperty(root,"deleted_at"));
    }
    private static long LegacySizeBytes(JsonElement item,string kind,string content)
    {
        if(kind=="text")return ByteCount(content);
        if(item.TryGetProperty("blob",out var blob)&&blob.ValueKind==JsonValueKind.Object&&blob.TryGetProperty("plaintext_bytes",out var bytes)&&bytes.TryGetInt64(out var value)&&value>=0)return value;
        if(kind=="image")try{return SyncCrypto.FromBase64Url(content).LongLength;}catch{throw new InvalidDataException("invalid_inline_image");}
        return 0;
    }
    private static void RequireAllowedProperties(JsonElement root,HashSet<string> names){if(root.ValueKind!=JsonValueKind.Object||root.EnumerateObject().Any(property=>!names.Contains(property.Name)))throw new InvalidDataException("invalid_event_payload");}
    private static void RequireOptionalNull(JsonElement root,string name){if(root.TryGetProperty(name,out var value)&&value.ValueKind!=JsonValueKind.Null)throw new InvalidDataException("invalid_event_payload");}
    private static string RequireStringProperty(JsonElement root,string name)=>root.TryGetProperty(name,out var value)&&value.ValueKind==JsonValueKind.String&&value.GetString() is{} text?text:throw new InvalidDataException("invalid_event_payload");
    private static T DeserializeExact<T>(JsonElement root,HashSet<string> names){if(root.EnumerateObject().Any(p=>!names.Contains(p.Name)))throw new InvalidDataException("invalid_event_payload");try{return root.Deserialize<T>()??throw new InvalidDataException("invalid_event_payload");}catch(JsonException){throw new InvalidDataException("invalid_event_payload");}}
    private static int ByteCount(string? value)=>value is null?0:Encoding.UTF8.GetByteCount(value);
    private static void RequireLowerHex(string value,int length){if(string.IsNullOrEmpty(value)||value.Length!=length||value.Any(c=>!(c is >= '0' and <= '9' or >= 'a' and <= 'f')))throw new InvalidDataException("invalid_event_payload");}
    private static void RequireUuid(string value,params int[] versions){if(string.IsNullOrEmpty(value)||value.Length!=36||value!=value.ToLowerInvariant()||!Guid.TryParseExact(value,"D",out _))throw new InvalidDataException("invalid_uuid");var version=value[14]-'0';if(!versions.Contains(version))throw new InvalidDataException("invalid_uuid_version");}
}

public sealed class EventPreparationException(string code):Exception(code){public string Code=>Message;}
