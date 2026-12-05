using System.Net;
using System.Net.Http.Headers;
using System.Net.WebSockets;
using System.Security.Authentication;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text.Json;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Server.Kestrel.Core;
using Microsoft.AspNetCore.Server.Kestrel.Https;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;
using PurePaste.Crypto;
using PurePaste.Storage;

namespace PurePaste.Sync;

public sealed class LanSyncServer : IAsyncDisposable
{
    private readonly LocalIdentity _identity;private readonly PurePasteDatabase _database;private readonly SyncStore _store;private readonly DpapiSecretVault _vault;private readonly X509Certificate2 _certificate;private readonly PairingService _pairing;private readonly KeyRotationService _rotation;private readonly BlobStore _blobs;private readonly string _assetRoot;private readonly InboundPayloadMaterializer _materializer;private readonly Func<ItemPayload,Task> _autoWrite;private readonly Action _blobWake;private readonly Action<string?> _epochChanged;private readonly LanRouteGenerations _routes;
    private WebApplication? _application;public int Port{get;private set;}
    public LanSyncServer(LocalIdentity identity,PurePasteDatabase database,SyncStore store,DpapiSecretVault vault,X509Certificate2 certificate,PairingService pairing,KeyRotationService rotation,BlobStore blobs,string dataRoot,LanRouteGenerations routes,InboundPayloadMaterializer materializer,Func<ItemPayload,Task> autoWrite,Action blobWake,Action<string?> epochChanged)
    {_identity=identity;_database=database;_store=store;_vault=vault;_certificate=certificate;_pairing=pairing;_rotation=rotation;_blobs=blobs;_routes=routes;_materializer=materializer;_autoWrite=autoWrite;_blobWake=blobWake;_epochChanged=epochChanged;_assetRoot=Path.Combine(dataRoot,"app-icons");Directory.CreateDirectory(_assetRoot);}

    public async Task StartAsync(CancellationToken ct)
    {
        var preferred=SyncCrypto.StableLanPort(_identity.DeviceId);Exception? last=null;
        for(var offset=0;offset<32;offset++)
        {
            var port=preferred+offset;if(port>49000)port=23000+(port-49001);
            try{var app=Build(port);await app.StartAsync(ct);_application=app;Port=port;return;}catch(Exception ex){last=ex;}
        }
        throw new IOException("没有可用的 PurePaste LAN 端口",last);
    }

    private WebApplication Build(int port)
    {
        var options=new WebApplicationOptions{ApplicationName=typeof(LanSyncServer).Assembly.FullName,EnvironmentName=Environments.Production};var builder=WebApplication.CreateSlimBuilder(options);builder.Services.ConfigureHttpJsonOptions(o=>o.SerializerOptions.PropertyNamingPolicy=JsonNamingPolicy.SnakeCaseLower);
        builder.WebHost.ConfigureKestrel(k=>{k.Limits.MaxRequestBodySize=8*1024*1024;k.ListenAnyIP(port,listen=>{listen.Protocols=HttpProtocols.Http1;listen.UseHttps(https=>{https.ServerCertificate=_certificate;https.SslProtocols=SslProtocols.Tls12|SslProtocols.Tls13;https.ClientCertificateMode=ClientCertificateMode.AllowCertificate;https.ClientCertificateValidation=(_,_,_)=>true;});});});
        var app=builder.Build();app.UseWebSockets(new WebSocketOptions{KeepAliveInterval=TimeSpan.FromSeconds(15)});
        app.Use(async(context,next)=>
        {
            context.Response.Headers["X-PurePaste-Protocol"]="2";
            if(context.Request.Path.StartsWithSegments("/v1")||context.Request.Path.StartsWithSegments("/lan/v1")){await Error(context,426,"unsupported_protocol_version","仅支持协议套件 v2");return;}
            var protocol=context.Request.Headers["X-PurePaste-Protocol"].ToString();if(protocol!="2"){await Error(context,426,string.IsNullOrEmpty(protocol)?"protocol_version_required":"unsupported_protocol_version","需要 X-PurePaste-Protocol: 2");return;}
            try{await next();}catch(PairRateLimitException){context.Response.Headers.RetryAfter="5";await Error(context,429,"rate_limited","配对请求过于频繁");}catch(InvalidDataException ex){await Error(context,400,ex.Message,"请求数据无效");}catch(CryptographicException){await Error(context,400,"authentication_failed","认证或密文校验失败");}catch(KeyNotFoundException ex){await Error(context,404,ex.Message,"请求记录不存在");}catch(InvalidOperationException ex){await Error(context,409,ex.Message,"当前状态冲突");}
        });
        app.Use(async(context,next)=>
        {
            var path=context.Request.Path;if(path.StartsWithSegments("/lan/v2/pair")||path=="/v2/health"){await next();return;}
            if(path.StartsWithSegments("/v2")||path=="/lan/v2/key-rotate"){if(!await AuthenticateLanAsync(context)){return;}}
            await next();
        });
        MapRoutes(app);return app;
    }

    private void MapRoutes(WebApplication app)
    {
        app.MapGet("/v2/health",()=>new HealthResponse(2,[2],1,1,"1.2",["https","wss"],new{event_plaintext_bytes=1048576,event_record_json_bytes=1500000,event_batch_json_bytes=8388608,event_batch_count=100,ws_read_limit_min_bytes=2097152,blob_chunk_bytes=4194304},new HealthCapabilities(true,true,true),Rfc3339Milliseconds.Now()));
        app.MapPost("/lan/v2/pair/request",async(HttpContext context,PairRequest request,CancellationToken ct)=>
        {
            var certificate=await context.Connection.GetClientCertificateAsync(ct)??throw new CryptographicException("pair_client_certificate_required");DeviceCertificateStore.RequireP256Certificate(certificate);var actualPin=DeviceCertificateStore.SpkiPin(certificate);if(!DeviceCertificateStore.FixedPinText(actualPin,request.TlsSpkiSha256))throw new CryptographicException("pair_client_pin_mismatch");return Results.Json(_pairing.Request(request,context.Connection.RemoteIpAddress?.ToString()??"unknown"),statusCode:202);
        });
        app.MapPost("/lan/v2/pair/reveal",(PairReveal request)=>_pairing.Reveal(request));
        app.MapPost("/lan/v2/pair/approve",(PairApprove request)=>{var response=_pairing.Approve(request);var state=response.GetType().GetProperty("state")?.GetValue(response)?.ToString();return Results.Json(response,statusCode:state=="pending"?202:200);});
        app.MapPost("/lan/v2/pair/confirm",(PairConfirm request,CancellationToken ct)=>_pairing.ConfirmAsync(request,ct));
        app.MapPost("/lan/v2/key-rotate",async(HttpContext context,KeyRotateRequest request,CancellationToken ct)=>
        {
            var device=context.Request.Headers["X-Device-Id"].ToString();var epoch=long.Parse(context.Request.Headers["X-Key-Epoch"]!);var result=await _rotation.ApplyAsync(request,device,epoch,ct);context.Response.OnCompleted(()=>{_epochChanged(result.HubUrl);return Task.CompletedTask;});return Results.Json(new{protocol_version=2,status=result.Status,to_key_epoch=request.ToKeyEpoch});
        });
        app.MapPost("/v2/events",HandleEventsAsync);
        app.MapGet("/v2/events",async(HttpContext context,CancellationToken ct)=>{var after=long.TryParse(context.Request.Query["after"],out var value)?value:0;var limit=int.TryParse(context.Request.Query["limit"],out var count)?count:100;if(after<0||limit is <1 or >100)throw new InvalidDataException("invalid_cursor");var space=Convert.ToString(context.Items["auth_space_id"])??throw new InvalidDataException("authentication_failed");return Results.Json(await _store.GetLocalBackfillAsync(after,limit,_identity.DeviceId,space,ct));});
        app.Map("/v2/ws",HandleWebSocketAsync);
        app.MapMethods("/v2/blobs/{blobId}",["HEAD"],async(HttpContext context,string blobId,CancellationToken ct)=>{var space=Convert.ToString(context.Items["auth_space_id"])??throw new InvalidDataException("authentication_failed");var epoch=context.Items["auth_key_epoch"] is long value?value:throw new InvalidDataException("authentication_failed");var h=await _blobs.HeadAsync(space,epoch,blobId,ct);if(!h.Exists)return Results.NotFound();context.Response.Headers["X-Key-Epoch"]=h.KeyEpoch.ToString();context.Response.Headers["X-Chunk-Count"]=h.Count.ToString();if(h.Frozen){context.Response.Headers["X-Blob-Manifest-Sha256"]=h.ManifestHash;context.Response.Headers["X-Ciphertext-Total-Bytes"]=h.Total.ToString();return Results.Ok();}context.Response.Headers["X-Uploaded-Ranges"]=h.Ranges;return Results.StatusCode(206);});
        app.MapPut("/v2/blobs/{blobId}/chunks/{index:int}",async(HttpContext context,string blobId,int index,CancellationToken ct)=>{var count=RequireInt(context,"X-Chunk-Count");var length=RequireLong(context,"X-Chunk-Length");var hash=context.Request.Headers["X-Chunk-Sha256"].ToString();var space=Convert.ToString(context.Items["auth_space_id"])??throw new InvalidDataException("authentication_failed");var epoch=context.Items["auth_key_epoch"] is long value?value:throw new InvalidDataException("authentication_failed");await _blobs.PutChunkAsync(space,epoch,blobId,index,count,length,hash,context.Request.Body,ct);return Results.NoContent();});
        app.MapGet("/v2/blobs/{blobId}/chunks/{index:int}",(HttpContext context,string blobId,int index)=>{var epoch=context.Items["auth_key_epoch"] is long value?value:throw new InvalidDataException("authentication_failed");var chunk=_blobs.OpenChunk(blobId,index);context.Response.Headers["X-Key-Epoch"]=epoch.ToString();context.Response.Headers["X-Chunk-Length"]=chunk.Manifest.Length.ToString();context.Response.Headers["X-Chunk-Sha256"]=chunk.Manifest.Sha256;context.Response.ContentLength=chunk.Manifest.Length;return Results.Stream(chunk.Stream,"application/octet-stream");});
        app.MapPost("/v2/blobs/{blobId}/complete",async(HttpContext context,string blobId,BlobCompleteRequest request,CancellationToken ct)=>{var space=Convert.ToString(context.Items["auth_space_id"])??throw new InvalidDataException("authentication_failed");var epoch=context.Items["auth_key_epoch"] is long value?value:throw new InvalidDataException("authentication_failed");await _blobs.CompleteAsync(space,epoch,blobId,request,ct);return Results.Json(new{protocol_version=2,status="frozen"});});
        app.MapPut("/v2/assets/app-icon/{iconHash}",PutIconAsync);app.MapGet("/v2/assets/app-icon/{iconHash}",GetIcon);
    }

    private async Task<IResult> HandleEventsAsync(HttpContext context,EventBatch batch,CancellationToken ct)
    {
        if(batch.ProtocolVersion!=2||batch.Events.Count>100)throw new InvalidDataException("invalid_event_batch");var state=await _database.GetSyncStateAsync(ct);var authenticated=Convert.ToString(context.Items["auth_device_id"])??throw new InvalidDataException("authentication_failed");var acks=new List<EventAck>();var rejected=new List<EventRejection>();var writes=new List<ItemPayload>();var hasBlob=false;
        foreach(var record in batch.Events)
        {
            try
            {
                var key=_vault.TryGet(state.SpaceId,state.KeyEpoch,"enc_key")??throw new CryptographicException();var decoded=EventEnvelopeFactory.Decrypt(record,key,authenticated,state.SpaceId,state.KeyEpoch);var payload=await _materializer.MaterializeAsync(decoded.Payload,record,"lan",ct);var committed=await _database.ApplyInboundAsync(record,payload,null,ct);if(committed==InboundCommitResult.SenderSequenceConflict)throw new InvalidDataException("sender_seq_conflict");acks.Add(new EventAck(2,record.EventId,record.SenderDeviceId,record.SenderSeq,record.SyncKey,record.SourceRevision,"peer_lan",committed==InboundCommitResult.IdempotentReplay?"already_committed":"committed",Rfc3339Milliseconds.Now(),null,_identity.DeviceId));if(payload is UpsertItemPayload{Item.Blob:not null})hasBlob=true;if(committed==InboundCommitResult.Committed&&payload is UpsertItemPayload item&&item.Item.Blob is null)writes.Add(item.Item);
            }
            catch(Exception ex) when(ex is InvalidDataException or CryptographicException){rejected.Add(new EventRejection(record.EventId,record.SenderDeviceId,record.SenderSeq,ex is CryptographicException?"decrypt_failed":ex.Message,"事件未提交"));}
        }
        if(hasBlob||writes.Count>0)context.Response.OnCompleted(async()=>{if(hasBlob)_blobWake();foreach(var item in writes)await _autoWrite(item);});return Results.Json(new EventBatchResponse(2,acks,rejected));
    }

    private async Task HandleWebSocketAsync(HttpContext context)
    {
        if(!context.WebSockets.IsWebSocketRequest){context.Response.StatusCode=400;return;}using var socket=await context.WebSockets.AcceptWebSocketAsync();var authenticated=Convert.ToString(context.Items["auth_device_id"])??throw new InvalidDataException("authentication_failed");var state=await _database.GetSyncStateAsync(context.RequestAborted);var bounds=await _store.GetLocalBackfillAsync(0,1,_identity.DeviceId,state.SpaceId,context.RequestAborted);var hello=JsonSerializer.SerializeToUtf8Bytes(new{type="hello",protocol_version=2,crypto_profile=1,latest_seq=bounds.LatestSeq,min_available_seq=bounds.MinAvailableSeq,server_time=Rfc3339Milliseconds.Now()});await socket.SendAsync(hello,WebSocketMessageType.Text,true,context.RequestAborted);while(socket.State==WebSocketState.Open){using var frame=await ReceiveWebSocketJsonAsync(socket,context.RequestAborted);if(frame is null)break;var root=frame.RootElement;if(root.GetProperty("protocol_version").GetInt32()!=2){await socket.CloseAsync(WebSocketCloseStatus.ProtocolError,"unsupported_protocol_version",context.RequestAborted);break;}switch(root.GetProperty("type").GetString())
        {
            case "ack":
                var received=root.GetProperty("ack").Deserialize<EventAck>()??throw new InvalidDataException("invalid_ack");if(received.SenderDeviceId!=_identity.DeviceId)throw new InvalidDataException("ack_sender_mismatch");await _store.CommitPeerBackfillAckAsync(authenticated,received,context.RequestAborted);await socket.SendAsync(JsonSerializer.SerializeToUtf8Bytes(new{type="ack_received",protocol_version=2,event_id=received.EventId}),WebSocketMessageType.Text,true,context.RequestAborted);break;
            case "event":
                var record=root.GetProperty("record").Deserialize<EventRecord>()??throw new InvalidDataException("invalid_event_record");state=await _database.GetSyncStateAsync(context.RequestAborted);var key=_vault.TryGet(state.SpaceId,state.KeyEpoch,"enc_key")??throw new CryptographicException();var decoded=EventEnvelopeFactory.Decrypt(record,key,authenticated,state.SpaceId,state.KeyEpoch);var payload=await _materializer.MaterializeAsync(decoded.Payload,record,"lan",context.RequestAborted);var result=await _database.ApplyInboundAsync(record,payload,null,context.RequestAborted);if(result==InboundCommitResult.SenderSequenceConflict)throw new InvalidDataException("sender_seq_conflict");var ack=new EventAck(2,record.EventId,record.SenderDeviceId,record.SenderSeq,record.SyncKey,record.SourceRevision,"peer_lan",result==InboundCommitResult.IdempotentReplay?"already_committed":"committed",Rfc3339Milliseconds.Now(),null,_identity.DeviceId);var response=JsonSerializer.SerializeToUtf8Bytes(new{type="ack",protocol_version=2,ack});await socket.SendAsync(response,WebSocketMessageType.Text,true,context.RequestAborted);if(payload is UpsertItemPayload{Item.Blob:not null})_blobWake();if(result==InboundCommitResult.Committed&&payload is UpsertItemPayload item&&item.Item.Blob is null)await _autoWrite(item.Item);break;
            default:break;
        }}
    }

    private async Task<IResult> PutIconAsync(HttpContext context,string iconHash,CancellationToken ct)
    {
        ValidateHash(iconHash);if(!MediaTypeHeaderValue.TryParse(context.Request.ContentType,out var contentType)||contentType.MediaType!="application/octet-stream")return Results.Json(new{protocol_version=2,error=new{code="unsupported_media_type",message="来源图标必须使用 application/octet-stream"}},statusCode:415);var space=Convert.ToString(context.Items["auth_space_id"])??throw new InvalidDataException("authentication_failed");var epoch=context.Items["auth_key_epoch"] is long value?value:throw new InvalidDataException("authentication_failed");using var memory=new MemoryStream();await context.Request.Body.CopyToAsync(memory,ct);var envelope=memory.ToArray();if(envelope.Length is <34 or >131072)throw new InvalidDataException("invalid_icon_length");var key=_vault.TryGet(space,epoch,"enc_key")??throw new CryptographicException();var plaintext=SyncCrypto.OpenAppIconEnvelope(envelope,key,space,epoch,iconHash);if(Convert.ToHexStringLower(SHA256.HashData(plaintext))!=iconHash)throw new InvalidDataException("icon_hash_mismatch");var target=IconPath(space,epoch,iconHash);Directory.CreateDirectory(Path.GetDirectoryName(target)!);var committed=!File.Exists(target);if(committed){var temp=target+"."+Guid.NewGuid().ToString("N")+".tmp";await File.WriteAllBytesAsync(temp,envelope,ct);try{File.Move(temp,target,false);}catch(IOException)when(File.Exists(target)){File.Delete(temp);committed=false;}}var decoded=PlainIconPath(iconHash);var decodedTemp=decoded+".tmp";await File.WriteAllBytesAsync(decodedTemp,plaintext,ct);File.Move(decodedTemp,decoded,true);return Results.Json(new{protocol_version=2,status=committed?"committed":"already_committed"});
    }

    private IResult GetIcon(HttpContext context,string iconHash)
    {
        ValidateHash(iconHash);var space=Convert.ToString(context.Items["auth_space_id"])??throw new InvalidDataException("authentication_failed");var epoch=context.Items["auth_key_epoch"] is long value?value:throw new InvalidDataException("authentication_failed");var path=IconPath(space,epoch,iconHash);if(!File.Exists(path))return Results.NotFound();context.Response.Headers["X-Key-Epoch"]=epoch.ToString();return Results.File(path,"application/octet-stream");
    }

    private async Task<bool> AuthenticateLanAsync(HttpContext context)
    {
        var device=context.Request.Headers["X-Device-Id"].ToString();var space=context.Request.Headers["X-Space-Id"].ToString();var epochText=context.Request.Headers["X-Key-Epoch"].ToString();var timestamp=context.Request.Headers["X-Timestamp"].ToString();var signature=context.Request.Headers["X-Lan-Signature"].ToString();if(!long.TryParse(epochText,out var epoch)){await Error(context,401,"authentication_failed","LAN 认证失败");return false;}
        var peer=await _store.FindPeerAsync(device,context.RequestAborted);var certificate=await context.Connection.GetClientCertificateAsync(context.RequestAborted);if(peer is null||certificate is null||!DeviceCertificateStore.FixedPin(certificate,peer.SpkiPin)){await Error(context,403,"untrusted_peer","设备证书未配对");return false;}
        var state=await _database.GetSyncStateAsync(context.RequestAborted);var rotationRetry=context.Request.Path=="/lan/v2/key-rotate"&&peer.AuthenticatedEpoch==state.KeyEpoch&&_rotation.CanAuthenticateRetry(space,device,epoch,state.KeyEpoch);var current=epoch==state.KeyEpoch&&peer.AuthenticatedEpoch==epoch;var key=_vault.TryGet(space,epoch,"lan_auth_key");var raw=context.Request.Path+context.Request.QueryString;if(key is null||space!=state.SpaceId||(!current&&!rotationRetry)||!SyncCrypto.VerifyLanHmac(signature,context.Request.Method,raw,timestamp,device,space,epoch,key,DateTimeOffset.UtcNow)){await Error(context,401,"authentication_failed","LAN 签名无效");return false;}
        var port=int.TryParse(context.Request.Headers["X-Lan-Port"],out var advertised)&&advertised is >0 and <=65535?advertised:peer.Port;var host=context.Connection.RemoteIpAddress?.ToString();if(host is not null&&port>0)await _store.RefreshInboundRouteAsync(device,host,port,context.RequestAborted);context.Items["auth_device_id"]=device;context.Items["auth_space_id"]=space;context.Items["auth_key_epoch"]=epoch;_routes.InboundAuthenticated(device);return true;
    }

    private string IconPath(string space,long epoch,string hash){ValidateHash(hash);if(!Guid.TryParseExact(space,"D",out var id)||epoch is <1 or >int.MaxValue)throw new InvalidDataException("invalid_icon_scope");return Path.Combine(_assetRoot,"envelopes",id.ToString("D"),epoch.ToString(),hash+".bin");}private string PlainIconPath(string hash){ValidateHash(hash);return Path.Combine(_assetRoot,hash+".png");}private static void ValidateHash(string h){if(h.Length!=64||h.Any(c=>!(c is >= '0' and <= '9' or >= 'a' and <= 'f')))throw new InvalidDataException("invalid_hash");}
    private static int RequireInt(HttpContext c,string name)=>int.TryParse(c.Request.Headers[name],out var v)?v:throw new InvalidDataException("invalid_header");private static long RequireLong(HttpContext c,string name)=>long.TryParse(c.Request.Headers[name],out var v)?v:throw new InvalidDataException("invalid_header");
    private static async Task Error(HttpContext c,int status,string code,string message){if(c.Response.HasStarted)return;c.Response.StatusCode=status;await c.Response.WriteAsJsonAsync(new{protocol_version=2,error=new{code,message}});}
    private static async Task<JsonDocument?> ReceiveWebSocketJsonAsync(WebSocket socket,CancellationToken ct){using var memory=new MemoryStream();var buffer=new byte[65536];while(true){var result=await socket.ReceiveAsync(buffer,ct);if(result.MessageType==WebSocketMessageType.Close){await socket.CloseAsync(WebSocketCloseStatus.NormalClosure,"",ct);return null;}await memory.WriteAsync(buffer.AsMemory(0,result.Count),ct);if(memory.Length>2*1024*1024){await socket.CloseAsync(WebSocketCloseStatus.MessageTooBig,"message_too_big",ct);return null;}if(result.EndOfMessage)break;}return JsonDocument.Parse(memory.ToArray());}
    public async ValueTask DisposeAsync(){if(_application is not null){await _application.StopAsync();await _application.DisposeAsync();}}
}
