using System.Net.Http.Json;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using PurePaste.Crypto;
using PurePaste.Storage;

namespace PurePaste.Sync;

public sealed record KeyRotateRequest(
    [property:JsonPropertyName("protocol_version")]int ProtocolVersion,[property:JsonPropertyName("crypto_profile")]int CryptoProfile,
    [property:JsonPropertyName("space_id")]string SpaceId,[property:JsonPropertyName("from_key_epoch")]long FromKeyEpoch,[property:JsonPropertyName("to_key_epoch")]long ToKeyEpoch,
    [property:JsonPropertyName("sender_device_id")]string SenderDeviceId,[property:JsonPropertyName("rotation_id")]string RotationId,[property:JsonPropertyName("created_at")]string CreatedAt,
    [property:JsonPropertyName("encrypted_payload")]string EncryptedPayload);
public sealed record KeyRotatePayload([property:JsonPropertyName("space_id")]string SpaceId,[property:JsonPropertyName("to_key_epoch")]long ToKeyEpoch,[property:JsonPropertyName("group_key")]string GroupKey,[property:JsonPropertyName("hub_url")]string? HubUrl,[property:JsonPropertyName("hub_token")]string? HubToken,[property:JsonPropertyName("rotated_by_device_id")]string RotatedByDeviceId);
public sealed record KeyRotationApplyResult(string Status,string? HubUrl);
public sealed record HubTokenHandoff(string SpaceId,long KeyEpoch,string Token,string CreatedAt);

/// <summary>Crash recoverable key rotation. DPAPI records are prepared before either epoch boundary is crossed.</summary>
public sealed class KeyRotationService
{
    private const string HubTokenHandoffPurpose="hub_token_handoff";
    private sealed record PendingRotation(long FromEpoch,long ToEpoch,byte[] GroupKey,string? HubToken,KeyRotateRequest Request,string Phase);
    private sealed record InboundRotation(string Fingerprint,string SpaceId,long FromEpoch,long ToEpoch,byte[] GroupKey,string? HubToken,string? HubUrl,string Phase);
    private sealed record RotationRetryBoundary(string SpaceId,string SenderDeviceId,long FromEpoch,long ToEpoch,string Phase);
    private readonly PurePasteDatabase _database;private readonly DpapiSecretVault _vault;private readonly string _deviceId;
    public KeyRotationService(PurePasteDatabase database,DpapiSecretVault vault,string deviceId){_database=database;_vault=vault;_deviceId=deviceId;}

    public async Task<KeyRotationApplyResult> ApplyAsync(KeyRotateRequest request,string authenticatedDevice,long authenticatedEpoch,CancellationToken ct)
    {
        if(request.ProtocolVersion!=2||request.CryptoProfile!=1||request.SenderDeviceId!=authenticatedDevice||request.FromKeyEpoch!=authenticatedEpoch)throw new InvalidOperationException("key_epoch_conflict");
        var fingerprint=Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(JsonSerializer.Serialize(request))));var purpose=InboundPurpose(request.RotationId);var persisted=ReadInbound(purpose);
        if(persisted is not null)
        {
            if(!FixedHex(persisted.Fingerprint,fingerprint))throw new InvalidOperationException("key_epoch_conflict");
            var recovered=await _database.GetSyncStateAsync(ct);if(persisted.Phase=="committed")return new("already_committed",persisted.HubUrl);var epoch=recovered.KeyEpoch;
            if(recovered.SpaceId!=persisted.SpaceId||(epoch!=persisted.FromEpoch&&epoch!=persisted.ToEpoch))throw new InvalidOperationException("key_epoch_conflict");
            _vault.PutEpoch(persisted.SpaceId,persisted.ToEpoch,persisted.GroupKey,persisted.HubToken);if(epoch==persisted.FromEpoch)await _database.RotateEpochAsync(persisted.FromEpoch,persisted.ToEpoch,ct);PersistInbound(purpose,persisted with{Phase="committed"});PersistRetryBoundary(request.SpaceId,request.SenderDeviceId,request.FromKeyEpoch,new(request.SpaceId,request.SenderDeviceId,request.FromKeyEpoch,request.ToKeyEpoch,"committed"));return new("committed",persisted.HubUrl);
        }
        var state=await _database.GetSyncStateAsync(ct);if(request.ProtocolVersion!=2||request.CryptoProfile!=1||request.SpaceId!=state.SpaceId||request.FromKeyEpoch!=state.KeyEpoch||request.FromKeyEpoch!=authenticatedEpoch||request.ToKeyEpoch<=request.FromKeyEpoch||request.ToKeyEpoch>int.MaxValue||request.SenderDeviceId!=authenticatedDevice)throw new InvalidOperationException("key_epoch_conflict");
        Rfc3339Milliseconds.Require(request.CreatedAt);if(!Uuid7.IsValid(request.RotationId))throw new InvalidDataException("invalid_rotation_id");var oldKey=_vault.TryGet(state.SpaceId,state.KeyEpoch,"enc_key")??throw new CryptographicException("missing_epoch_key");var envelope=SyncCrypto.FromBase64Url(request.EncryptedPayload);if(envelope.Length<30||envelope[1]!=0)throw new CryptographicException("invalid_rotation_envelope");
        var opened=SyncCrypto.OpenEnvelope(envelope,oldKey,flags=>SyncCrypto.KeyRotateAadBytes(request.SpaceId,request.FromKeyEpoch,request.ToKeyEpoch,request.RotationId,request.SenderDeviceId,request.CreatedAt,flags));var payload=JsonSerializer.Deserialize<KeyRotatePayload>(opened.Plaintext)??throw new InvalidDataException("invalid_rotation_payload");
        if(payload.SpaceId!=request.SpaceId||payload.ToKeyEpoch!=request.ToKeyEpoch||payload.RotatedByDeviceId!=request.SenderDeviceId||payload.HubToken==string.Empty)throw new InvalidDataException("invalid_rotation_payload");if(payload.HubUrl is not null){if(!Uri.TryCreate(payload.HubUrl,UriKind.Absolute,out var hubUri))throw new InvalidDataException("invalid_hub_url");SecureEndpoint.RequireHttps(hubUri,"hub_url");}var groupKey=SyncCrypto.FromBase64Url(payload.GroupKey);if(groupKey.Length!=32)throw new InvalidDataException("invalid_group_key");
        var oldTokenBytes=_vault.TryGet(request.SpaceId,request.FromKeyEpoch,"hub_token");var oldToken=oldTokenBytes is null?null:Encoding.UTF8.GetString(oldTokenBytes);if(oldToken is not null&&(payload.HubToken is null||string.Equals(payload.HubToken,oldToken,StringComparison.Ordinal)))throw new InvalidDataException("hub_token_must_rotate");var record=new InboundRotation(fingerprint,request.SpaceId,request.FromKeyEpoch,request.ToKeyEpoch,groupKey,payload.HubToken,payload.HubUrl,"prepared");PersistInbound(purpose,record);PersistRetryBoundary(request.SpaceId,request.SenderDeviceId,request.FromKeyEpoch,new(request.SpaceId,request.SenderDeviceId,request.FromKeyEpoch,request.ToKeyEpoch,"prepared"));
        _vault.PutEpoch(request.SpaceId,request.ToKeyEpoch,groupKey,payload.HubToken);await _database.RotateEpochAsync(request.FromKeyEpoch,request.ToKeyEpoch,ct);PersistInbound(purpose,record with{Phase="committed"});PersistRetryBoundary(request.SpaceId,request.SenderDeviceId,request.FromKeyEpoch,new(request.SpaceId,request.SenderDeviceId,request.FromKeyEpoch,request.ToKeyEpoch,"committed"));return new("committed",payload.HubUrl);
    }

    public async Task<long> RotateAndDistributeAsync(SyncStore store,X509Certificate2 certificate,int localPort,bool hubConfigured,string? hubUrl,string? newHubToken,CancellationToken ct)
    {
        if(newHubToken is not null&&string.IsNullOrWhiteSpace(newHubToken))throw new ArgumentException("invalid_hub_token",nameof(newHubToken));
        var state=await _database.GetSyncStateAsync(ct);var pending=ReadPending();
        if(pending is not null&&pending.Request.SpaceId==state.SpaceId&&pending.Phase=="prepared"&&state.KeyEpoch==pending.ToEpoch){WritePending(pending with{Phase="committed"});PersistHubTokenHandoff(pending);return pending.ToEpoch;}
        if(pending is not null&&pending.Request.SpaceId==state.SpaceId&&pending.Phase=="committed"&&state.KeyEpoch==pending.ToEpoch){PersistHubTokenHandoff(pending);return pending.ToEpoch;}
        if(pending is null||pending.Request.SpaceId!=state.SpaceId||pending.Phase=="settled"||pending.FromEpoch!=state.KeyEpoch)
        {
            if(hubUrl is not null){if(!Uri.TryCreate(hubUrl,UriKind.Absolute,out var hubUri))throw new InvalidDataException("invalid_hub_url");SecureEndpoint.RequireHttps(hubUri,"hub_url");}if(hubConfigured&&hubUrl is null)throw new InvalidOperationException("hub_url_required");var to=checked(state.KeyEpoch+1);if(to>int.MaxValue)throw new InvalidOperationException("key_epoch_exhausted");var group=SyncCrypto.GenerateGroupKey();var oldEnc=_vault.TryGet(state.SpaceId,state.KeyEpoch,"enc_key")??throw new InvalidOperationException("missing_epoch_key");var existingBytes=_vault.TryGet(state.SpaceId,state.KeyEpoch,"hub_token");var existing=existingBytes is null?null:Encoding.UTF8.GetString(existingBytes);string? token=null;if(hubConfigured){token=newHubToken??SyncCrypto.Base64Url(RandomNumberGenerator.GetBytes(32));if(string.Equals(token,existing,StringComparison.Ordinal))throw new InvalidOperationException("hub_token_must_rotate");}var rotationId=Uuid7.NewString();var created=Rfc3339Milliseconds.Now();var plain=JsonSerializer.SerializeToUtf8Bytes(new{space_id=state.SpaceId,to_key_epoch=to,group_key=SyncCrypto.Base64Url(group),hub_url=hubConfigured?hubUrl:null,hub_token=token,rotated_by_device_id=_deviceId});var envelope=SyncCrypto.SealEnvelope(plain,oldEnc,SyncCrypto.KeyRotateAadBytes(state.SpaceId,state.KeyEpoch,to,rotationId,_deviceId,created));var body=new KeyRotateRequest(2,1,state.SpaceId,state.KeyEpoch,to,_deviceId,rotationId,created,SyncCrypto.Base64Url(envelope));pending=new PendingRotation(state.KeyEpoch,to,group,token,body,"prepared");WritePending(pending);PersistHubTokenHandoff(pending);
        }
        else if(newHubToken is not null&&!string.Equals(newHubToken,pending.HubToken,StringComparison.Ordinal))throw new InvalidOperationException("rotation_retry_token_conflict");
        var peers=await store.GetPeerRoutesAsync(ct);if(peers.Count>0&&localPort<=0)throw new InvalidOperationException("lan_not_running");var oldAuth=_vault.TryGet(pending.Request.SpaceId,pending.FromEpoch,"lan_auth_key")??throw new InvalidOperationException("missing_lan_key");
        foreach(var peer in peers)
        {
            using var handler=DeviceCertificateStore.CreatePinnedHandler(certificate,peer.SpkiPin);handler.AllowAutoRedirect=false;using var client=new HttpClient(handler){BaseAddress=new Uri($"https://{(peer.Host.Contains(':')?$"[{peer.Host}]":peer.Host)}:{peer.Port}")};var path="/lan/v2/key-rotate";var timestamp=DateTimeOffset.UtcNow.ToUnixTimeSeconds().ToString();using var request=new HttpRequestMessage(HttpMethod.Post,path){Content=JsonContent.Create(pending.Request)};request.Headers.Add("X-PurePaste-Protocol","2");request.Headers.Add("X-Device-Id",_deviceId);request.Headers.Add("X-Space-Id",pending.Request.SpaceId);request.Headers.Add("X-Key-Epoch",pending.FromEpoch.ToString());request.Headers.Add("X-Timestamp",timestamp);request.Headers.Add("X-Lan-Port",localPort.ToString());request.Headers.Add("X-Lan-Signature",SyncCrypto.LanHmacSignature("POST",path,timestamp,_deviceId,pending.Request.SpaceId,pending.FromEpoch,oldAuth));using var response=await client.SendAsync(request,HttpCompletionOption.ResponseHeadersRead,ct);response.EnsureSuccessStatusCode();
        }
        _vault.PutEpoch(pending.Request.SpaceId,pending.ToEpoch,pending.GroupKey,pending.HubToken);await _database.RotateEpochAsync(pending.FromEpoch,pending.ToEpoch,ct);WritePending(pending with{Phase="committed"});PersistHubTokenHandoff(pending);return pending.ToEpoch;
    }

    public void MarkRuntimeAdopted(long epoch){var pending=ReadPending();if(pending is not null&&(pending.Phase is "prepared" or "committed")&&pending.ToEpoch==epoch){PersistHubTokenHandoff(pending);WritePending(pending with{Phase="settled"});}}
    public async Task<HubTokenHandoff?> ReadHubTokenHandoffAsync(CancellationToken ct=default){var bytes=_vault.TryGetDeviceSecret(_deviceId,HubTokenHandoffPurpose);if(bytes is null)return null;var handoff=JsonSerializer.Deserialize<HubTokenHandoff>(bytes)??throw new InvalidDataException("invalid_hub_token_handoff");var state=await _database.GetSyncStateAsync(ct);return handoff.SpaceId==state.SpaceId&&handoff.KeyEpoch==state.KeyEpoch?handoff:null;}
    public void ClearHubTokenHandoff()=>_vault.DeleteDeviceSecret(_deviceId,HubTokenHandoffPurpose);
    public bool CanAuthenticateRetry(string spaceId,string senderDeviceId,long fromEpoch,long currentEpoch){var bytes=_vault.TryGetDeviceSecret(_deviceId,RetryPurpose(spaceId,senderDeviceId,fromEpoch));if(bytes is null)return false;var boundary=JsonSerializer.Deserialize<RotationRetryBoundary>(bytes);return boundary is not null&&boundary.SpaceId==spaceId&&boundary.SenderDeviceId==senderDeviceId&&boundary.FromEpoch==fromEpoch&&boundary.ToEpoch==currentEpoch&&boundary.ToEpoch>boundary.FromEpoch&&boundary.Phase is "prepared" or "committed";}
    private string InboundPurpose(string rotationId)=>"rotation_"+rotationId.Replace("-","");
    private InboundRotation? ReadInbound(string purpose){var bytes=_vault.TryGetDeviceSecret(_deviceId,purpose);return bytes is null?null:JsonSerializer.Deserialize<InboundRotation>(bytes);}
    private void PersistInbound(string purpose,InboundRotation value)=>_vault.PutDeviceSecret(_deviceId,purpose,JsonSerializer.SerializeToUtf8Bytes(value));
    private string RetryPurpose(string spaceId,string senderDeviceId,long fromEpoch)=>"rotation_retry_"+Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(spaceId+":"+senderDeviceId+":"+fromEpoch)))[..32];
    private void PersistRetryBoundary(string spaceId,string senderDeviceId,long fromEpoch,RotationRetryBoundary value)=>_vault.PutDeviceSecret(_deviceId,RetryPurpose(spaceId,senderDeviceId,fromEpoch),JsonSerializer.SerializeToUtf8Bytes(value));
    private PendingRotation? ReadPending(){var bytes=_vault.TryGetDeviceSecret(_deviceId,"rotation_pending");return bytes is null?null:JsonSerializer.Deserialize<PendingRotation>(bytes);}
    private void WritePending(PendingRotation value)=>_vault.PutDeviceSecret(_deviceId,"rotation_pending",JsonSerializer.SerializeToUtf8Bytes(value));
    private void PersistHubTokenHandoff(PendingRotation value){if(value.HubToken is not null)_vault.PutDeviceSecret(_deviceId,HubTokenHandoffPurpose,JsonSerializer.SerializeToUtf8Bytes(new HubTokenHandoff(value.Request.SpaceId,value.ToEpoch,value.HubToken,value.Request.CreatedAt)));}
    private static bool FixedHex(string left,string right)=>left.Length==right.Length&&CryptographicOperations.FixedTimeEquals(Convert.FromHexString(left),Convert.FromHexString(right));
}
