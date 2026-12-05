using System.Net.Http.Json;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text.Json;
using PurePaste.Crypto;
using PurePaste.Storage;

namespace PurePaste.Sync;

public sealed record PairTarget
{
    public Uri BaseUri{get;}public string DeviceId{get;}public string TlsSpkiSha256{get;}public string? RequestId{get;}
    public PairTarget(Uri baseUri,string deviceId,string tlsSpkiSha256,string? requestId=null){BaseUri=SecureEndpoint.RequireHttps(baseUri,nameof(baseUri));if(deviceId.Length!=36||deviceId[14]!='4'||!Guid.TryParseExact(deviceId,"D",out _))throw new ArgumentException("invalid_device_id",nameof(deviceId));if(requestId is not null&&(!Guid.TryParseExact(requestId,"D",out var parsedRequest)||parsedRequest.Version!=4))throw new ArgumentException("invalid_request_id",nameof(requestId));DeviceCertificateStore.RequirePin(tlsSpkiSha256,nameof(tlsSpkiSha256));DeviceId=deviceId;TlsSpkiSha256=tlsSpkiSha256;RequestId=requestId;}
}
public sealed record PairingOutcome(string SpaceId,string SpaceName,long KeyEpoch,string PeerDeviceId,string PeerName,string? HubUrl);

/// <summary>Applicant-side two phase pairing. The DPAPI record is the recovery boundary for an accepted SAS.</summary>
public sealed class PairingClient
{
    private const string PendingPurpose="pair_applicant_pending";
    private sealed record ApplicantCommit(string RequestId,string BaseUri,string TargetDeviceId,string TargetPin,byte[] PairKey,byte[] Transcript,string State,string ExpiresAt,BootstrapPayload Bootstrap);
    private readonly LocalIdentity _identity;private readonly X509Certificate2 _certificate;private readonly PurePasteDatabase _database;private readonly SyncStore _store;private readonly DpapiSecretVault _vault;
    public PairingClient(LocalIdentity identity,X509Certificate2 certificate,PurePasteDatabase database,SyncStore store,DpapiSecretVault vault){_identity=identity;_certificate=certificate;_database=database;_store=store;_vault=vault;}

    public async Task<PairingOutcome> PairAsync(PairTarget target,Func<string,CancellationToken,Task<bool>> confirmSas,bool replaceExistingSpace,Func<CancellationToken,Task>? beforeSwitch=null,Func<PairingOutcome,CancellationToken,Task>? afterSwitch=null,CancellationToken ct=default)
    {
        var requestId=target.RequestId??Guid.NewGuid().ToString("D");using var ephemeral=ECDiffieHellman.Create(ECCurve.NamedCurves.nistP256);var nonce=RandomNumberGenerator.GetBytes(32);var publicKey=SyncCrypto.Base64Url(PairingCrypto.PublicSec1(ephemeral));var nonceText=SyncCrypto.Base64Url(nonce);var localPin=DeviceCertificateStore.SpkiPin(_certificate);var applicantBinding=PairingCrypto.Binding("applicant",requestId,_identity.DeviceId,publicKey,nonceText,localPin);var commitment=SyncCrypto.Base64Url(PairingCrypto.Commitment(applicantBinding));
        using var client=CreateClient(target.BaseUri,target.TlsSpkiSha256);
        var request=new PairRequest(2,requestId,_identity.DeviceId,_identity.DeviceName,"windows",typeof(PairingClient).Assembly.GetName().Version?.ToString()??"2.0.0",publicKey,commitment,localPin,replaceExistingSpace);
        using var initial=await SendAsync(client,"/lan/v2/pair/request",request,ct);var first=initial.RootElement;var responsePin=first.GetProperty("tls_spki_sha256").GetString()??"";if(first.GetProperty("protocol_version").GetInt32()!=2||first.GetProperty("device_id").GetString()!=target.DeviceId||!DeviceCertificateStore.FixedPinText(responsePin,target.TlsSpkiSha256))throw new InvalidDataException("pair_target_mismatch");
        var approverPublic=first.GetProperty("ephemeral_public_key").GetString()!;var approverCommit=first.GetProperty("approver_nonce_commitment").GetString()!;
        using var revealed=await SendAsync(client,"/lan/v2/pair/reveal",new PairReveal(2,requestId,nonceText),ct);var approverNonceText=revealed.RootElement.GetProperty("approver_nonce").GetString()!;var approverBinding=PairingCrypto.Binding("approver",requestId,target.DeviceId,approverPublic,approverNonceText,target.TlsSpkiSha256);if(!CryptographicOperations.FixedTimeEquals(PairingCrypto.Commitment(approverBinding),SyncCrypto.FromBase64Url(approverCommit)))throw new CryptographicException("approver_commitment_mismatch");
        var transcript=PairingCrypto.Transcript(applicantBinding,approverBinding);var pairKey=PairingCrypto.PairKey(ephemeral,SyncCrypto.FromBase64Url(approverPublic),nonce,SyncCrypto.FromBase64Url(approverNonceText),requestId,transcript);var expectedApprover=PairingCrypto.Proof(pairKey,"approver",transcript);if(!CryptographicOperations.FixedTimeEquals(expectedApprover,SyncCrypto.FromBase64Url(revealed.RootElement.GetProperty("approver_proof").GetString()!)))throw new CryptographicException("approver_proof_mismatch");var sas=PairingCrypto.Sas(pairKey,transcript);if(!await confirmSas(sas,ct)){await ConfirmAsync(client,requestId,false,pairKey,transcript,ct);throw new InvalidOperationException("pair_rejected");}
        JsonDocument approved;while(true){approved=await SendAsync(client,"/lan/v2/pair/approve",new PairApprove(2,requestId,true,SyncCrypto.Base64Url(PairingCrypto.Proof(pairKey,"applicant",transcript))),ct);if(approved.RootElement.GetProperty("state").GetString()=="approved")break;approved.Dispose();await Task.Delay(1000,ct);}
        using(approved)
        {
            var expires=approved.RootElement.GetProperty("commit_expires_at").GetString()??throw new InvalidDataException("missing_commit_expiry");Rfc3339Milliseconds.Require(expires);var envelope=SyncCrypto.FromBase64Url(approved.RootElement.GetProperty("encrypted_bootstrap").GetString()!);var hash=Convert.ToHexStringLower(transcript);var opened=SyncCrypto.OpenEnvelope(envelope,pairKey,flags=>{if(flags!=0)throw new CryptographicException("invalid_bootstrap_flags");return SyncCrypto.PairBootstrapAadBytes(requestId,hash);});var bootstrap=JsonSerializer.Deserialize<BootstrapPayload>(opened.Plaintext)??throw new InvalidDataException("invalid_bootstrap");ValidateBootstrap(bootstrap);if(bootstrap.ApproverDeviceId!=target.DeviceId||!DeviceCertificateStore.FixedPinText(bootstrap.ApproverTlsSpki,target.TlsSpkiSha256))throw new InvalidDataException("pair_target_mismatch");
            var pending=new ApplicantCommit(requestId,target.BaseUri.AbsoluteUri,target.DeviceId,target.TlsSpkiSha256,pairKey,transcript,"prepared",expires,bootstrap);Persist(pending);
            if(beforeSwitch is not null)await beforeSwitch(ct);
            return await CommitAndConfirmAsync(pending,client,afterSwitch,ct);
        }
    }

    /// <summary>Resumes only a previously accepted true-confirm. It never guesses an abort after local commit.</summary>
    public async Task<PairingOutcome?> ResumePendingConfirmAsync(Func<CancellationToken,Task>? beforeSwitch,Func<PairingOutcome,CancellationToken,Task>? afterSwitch,CancellationToken ct=default)
    {
        var pending=Load();if(pending is null||pending.State=="confirmed")return null;
        if(DateTimeOffset.ParseExact(pending.ExpiresAt,Rfc3339Milliseconds.Format,System.Globalization.CultureInfo.InvariantCulture)<DateTimeOffset.UtcNow)throw new InvalidOperationException("pair_commit_expired");
        var uri=SecureEndpoint.RequireHttps(new Uri(pending.BaseUri),"pair_target");using var client=CreateClient(uri,pending.TargetPin);
        if(beforeSwitch is not null)await beforeSwitch(ct);
        return await CommitAndConfirmAsync(pending,client,afterSwitch,ct);
    }

    private async Task<PairingOutcome> CommitAndConfirmAsync(ApplicantCommit pending,HttpClient client,Func<PairingOutcome,CancellationToken,Task>? afterSwitch,CancellationToken ct)
    {
        var bootstrap=pending.Bootstrap;var outcome=new PairingOutcome(bootstrap.SpaceId,bootstrap.SpaceName,bootstrap.KeyEpoch,bootstrap.ApproverDeviceId,bootstrap.ApproverDeviceName,bootstrap.HubUrl);
        if(pending.State=="prepared")
        {
            var groupKey=SyncCrypto.FromBase64Url(bootstrap.GroupKey);_vault.PutEpoch(bootstrap.SpaceId,bootstrap.KeyEpoch,groupKey,bootstrap.HubToken);await _database.AtomicSwitchSpaceAsync(bootstrap.SpaceId,bootstrap.SpaceName,bootstrap.KeyEpoch,ct);pending=pending with{State="local_committed"};Persist(pending);
        }
        await _store.UpsertPeerAsync(bootstrap.ApproverDeviceId,bootstrap.ApproverDeviceName,"windows",bootstrap.ApproverTlsSpki,bootstrap.KeyEpoch,ct);var endpoint=new Uri(pending.BaseUri);await _store.RefreshInboundRouteAsync(bootstrap.ApproverDeviceId,endpoint.Host,endpoint.Port,ct);
        if(afterSwitch is not null)await afterSwitch(outcome,ct);
        await ConfirmAsync(client,pending.RequestId,true,pending.PairKey,pending.Transcript,ct);Persist(pending with{State="confirmed"});return outcome;
    }

    private static void ValidateBootstrap(BootstrapPayload bootstrap)
    {
        if(!Guid.TryParseExact(bootstrap.SpaceId,"D",out _)||bootstrap.KeyEpoch<1||SyncCrypto.FromBase64Url(bootstrap.GroupKey).Length!=32)throw new InvalidDataException("invalid_bootstrap");
        if(bootstrap.HubUrl is not null){if(!Uri.TryCreate(bootstrap.HubUrl,UriKind.Absolute,out var hubUri))throw new InvalidDataException("invalid_hub_url");SecureEndpoint.RequireHttps(hubUri,"hub_url");}
    }
    private HttpClient CreateClient(Uri uri,string pin){var handler=DeviceCertificateStore.CreatePinnedHandler(_certificate,pin);handler.AllowAutoRedirect=false;return new HttpClient(handler){BaseAddress=SecureEndpoint.RequireHttps(uri,"pair_target"),Timeout=TimeSpan.FromSeconds(30)};}
    private void Persist(ApplicantCommit value)=>_vault.PutDeviceSecret(_identity.DeviceId,PendingPurpose,JsonSerializer.SerializeToUtf8Bytes(value));
    private ApplicantCommit? Load(){var bytes=_vault.TryGetDeviceSecret(_identity.DeviceId,PendingPurpose);return bytes is null?null:JsonSerializer.Deserialize<ApplicantCommit>(bytes);}
    private static async Task ConfirmAsync(HttpClient client,string id,bool accepted,byte[] key,byte[] transcript,CancellationToken ct){using var _=await SendAsync(client,"/lan/v2/pair/confirm",new PairConfirm(2,id,accepted,SyncCrypto.Base64Url(PairingCrypto.ConfirmProof(key,id,transcript,accepted))),ct);}
    private static async Task<JsonDocument> SendAsync<T>(HttpClient client,string path,T body,CancellationToken ct){using var request=new HttpRequestMessage(HttpMethod.Post,path){Content=JsonContent.Create(body)};request.Headers.Add("X-PurePaste-Protocol","2");using var response=await client.SendAsync(request,HttpCompletionOption.ResponseHeadersRead,ct);response.EnsureSuccessStatusCode();return JsonDocument.Parse(await response.Content.ReadAsByteArrayAsync(ct));}
    private sealed record BootstrapPayload([property:System.Text.Json.Serialization.JsonPropertyName("space_id")]string SpaceId,[property:System.Text.Json.Serialization.JsonPropertyName("space_name")]string SpaceName,[property:System.Text.Json.Serialization.JsonPropertyName("key_epoch")]long KeyEpoch,[property:System.Text.Json.Serialization.JsonPropertyName("group_key")]string GroupKey,[property:System.Text.Json.Serialization.JsonPropertyName("hub_url")]string? HubUrl,[property:System.Text.Json.Serialization.JsonPropertyName("hub_token")]string? HubToken,[property:System.Text.Json.Serialization.JsonPropertyName("approver_device_id")]string ApproverDeviceId,[property:System.Text.Json.Serialization.JsonPropertyName("approver_device_name")]string ApproverDeviceName,[property:System.Text.Json.Serialization.JsonPropertyName("approver_tls_spki")]string ApproverTlsSpki);
}
