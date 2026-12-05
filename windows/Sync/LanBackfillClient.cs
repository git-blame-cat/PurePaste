using System.Collections.Concurrent;
using System.Net.Http.Json;
using System.Net.WebSockets;
using System.Security.Cryptography.X509Certificates;
using System.Text.Json;
using PurePaste.Crypto;
using PurePaste.Storage;

namespace PurePaste.Sync;

/// <summary>Per-peer Lane 2 puller. A cursor moves only after local commit and the peer has durably accepted the route ACK.</summary>
public sealed class LanBackfillClient : IAsyncDisposable
{
    private sealed class AckConnection(ClientWebSocket socket,HttpMessageInvoker invoker):IAsyncDisposable{public ClientWebSocket Socket{get;}=socket;public ValueTask DisposeAsync(){Socket.Dispose();invoker.Dispose();return ValueTask.CompletedTask;}}
    private readonly PurePasteDatabase _database;
    private readonly SyncStore _store;
    private readonly LocalIdentity _identity;
    private readonly X509Certificate2 _certificate;
    private readonly DpapiSecretVault _vault;
    private readonly InboundPayloadMaterializer _materializer;
    private readonly Func<ItemPayload,Task> _autoWrite;
    private readonly Action _blobWake;
    private readonly Func<int> _localPort;
    private readonly CancellationTokenSource _shutdown=new();
    private readonly ConcurrentDictionary<string,Task> _running=new(StringComparer.Ordinal);

    public LanBackfillClient(PurePasteDatabase database,SyncStore store,LocalIdentity identity,X509Certificate2 certificate,DpapiSecretVault vault,InboundPayloadMaterializer materializer,Func<ItemPayload,Task> autoWrite,Action blobWake,Func<int> localPort)
    {_database=database;_store=store;_identity=identity;_certificate=certificate;_vault=vault;_materializer=materializer;_autoWrite=autoWrite;_blobWake=blobWake;_localPort=localPort;}

    public void Trigger(PeerRoute peer)
    {
        if(_shutdown.IsCancellationRequested||string.IsNullOrEmpty(peer.Host)||peer.Port==0)return;
        _running.GetOrAdd(peer.DeviceId,_peerKey=>Task.Run(async()=>
        {
            try{await PullAsync(peer,_shutdown.Token);}catch(OperationCanceledException)when(_shutdown.IsCancellationRequested){}catch{/* discovery will trigger a bounded retry */}
            finally{_running.TryRemove(peer.DeviceId,out _);}
        },_shutdown.Token));
    }

    private async Task PullAsync(PeerRoute peer,CancellationToken ct)
    {
        var localPort=_localPort();if(localPort<=0)return;var state=await _database.GetSyncStateAsync(ct);if(peer.AuthenticatedEpoch!=state.KeyEpoch)return;
        var authKey=_vault.TryGet(state.SpaceId,state.KeyEpoch,"lan_auth_key")??throw new InvalidDataException("missing_lan_key");
        using var handler=DeviceCertificateStore.CreatePinnedHandler(_certificate,peer.SpkiPin);
        using var http=new HttpClient(handler){BaseAddress=new Uri($"https://{FormatHost(peer.Host)}:{peer.Port}"),Timeout=Timeout.InfiniteTimeSpan};
        var authenticator=new LanRequestAuthenticator(_identity,state.SpaceId,authKey,localPort);
        await using var ackConnection=await OpenAckSocketAsync(peer,state,authKey,localPort,ct);var ackSocket=ackConnection.Socket;
        var cursor=await _store.GetLanCursorAsync(peer.DeviceId,ct);
        while(!ct.IsCancellationRequested)
        {
            var path=$"/v2/events?after={cursor}&limit=100";using var request=new HttpRequestMessage(HttpMethod.Get,path);await authenticator.ApplyAsync(request,path,state.KeyEpoch,ct);using var response=await http.SendAsync(request,HttpCompletionOption.ResponseHeadersRead,ct);response.EnsureSuccessStatusCode();var page=await response.Content.ReadFromJsonAsync<BackfillPage>(cancellationToken:ct)??throw new InvalidDataException("invalid_backfill");if(page.ProtocolVersion!=2)throw new InvalidDataException("unsupported_protocol_version");
            if(page.MinAvailableSeq>cursor+1){cursor=await _store.AdvanceLanRetentionBoundaryAsync(peer.DeviceId,page.MinAvailableSeq,ct);}
            foreach(var entry in page.Events.OrderBy(x=>x.HubSeq))
            {
                if(entry.HubSeq<=cursor)continue;if(entry.HubSeq!=cursor+1||entry.Record.SenderSeq!=entry.HubSeq)throw new InvalidDataException("lan_sequence_gap");
                var record=entry.Record;var key=_vault.TryGet(record.SpaceId,record.KeyEpoch,"enc_key")??throw new InvalidDataException("missing_epoch_key");var decoded=EventEnvelopeFactory.Decrypt(record,key,peer.DeviceId,state.SpaceId,state.KeyEpoch);var materialized=await _materializer.MaterializeAsync(decoded.Payload,record,"lan",ct);var result=await _database.ApplyInboundAsync(record,materialized,null,ct);if(result==InboundCommitResult.SenderSequenceConflict)throw new InvalidDataException("sender_seq_conflict");
                var ack=new EventAck(2,record.EventId,record.SenderDeviceId,record.SenderSeq,record.SyncKey,record.SourceRevision,"peer_lan",result==InboundCommitResult.IdempotentReplay?"already_committed":"committed",Rfc3339Milliseconds.Now(),null,_identity.DeviceId);await SendAckAsync(ackSocket,ack,ct);
                if(!await _store.TryAdvanceLanCursorAsync(peer.DeviceId,cursor,entry.HubSeq,ct))throw new InvalidDataException("lan_cursor_race");cursor=entry.HubSeq;if(materialized is UpsertItemPayload{Item.Blob:not null})_blobWake();if(result==InboundCommitResult.Committed&&materialized is UpsertItemPayload item&&item.Item.Blob is null)await _autoWrite(item.Item);
            }
            if(cursor>=page.LatestSeq)break;if(!page.HasMore||page.Events.Count==0)throw new InvalidDataException("lan_sequence_gap");
        }
        if(ackSocket.State==WebSocketState.Open)await ackSocket.CloseAsync(WebSocketCloseStatus.NormalClosure,"backfill_complete",ct);
    }

    private async Task<AckConnection> OpenAckSocketAsync(PeerRoute peer,SyncState state,byte[] authKey,int localPort,CancellationToken ct)
    {
        var socket=new ClientWebSocket();var handler=DeviceCertificateStore.CreatePinnedHandler(_certificate,peer.SpkiPin);var invoker=new HttpMessageInvoker(handler);try
        {
            var timestamp=DateTimeOffset.UtcNow.ToUnixTimeSeconds().ToString();socket.Options.SetRequestHeader("X-PurePaste-Protocol","2");socket.Options.SetRequestHeader("X-Device-Id",_identity.DeviceId);socket.Options.SetRequestHeader("X-Space-Id",state.SpaceId);socket.Options.SetRequestHeader("X-Key-Epoch",state.KeyEpoch.ToString());socket.Options.SetRequestHeader("X-Timestamp",timestamp);socket.Options.SetRequestHeader("X-Lan-Port",localPort.ToString());socket.Options.SetRequestHeader("X-Lan-Signature",SyncCrypto.LanHmacSignature("GET","/v2/ws",timestamp,_identity.DeviceId,state.SpaceId,state.KeyEpoch,authKey));await socket.ConnectAsync(new Uri($"wss://{FormatHost(peer.Host)}:{peer.Port}/v2/ws"),invoker,ct);using var hello=await ReceiveAsync(socket,ct);if(hello.RootElement.GetProperty("protocol_version").GetInt32()!=2||hello.RootElement.GetProperty("type").GetString()!="hello")throw new InvalidDataException("invalid_ws_hello");return new AckConnection(socket,invoker);
        }
        catch{socket.Dispose();invoker.Dispose();throw;}
    }

    private static async Task SendAckAsync(ClientWebSocket socket,EventAck ack,CancellationToken ct){var frame=JsonSerializer.SerializeToUtf8Bytes(new{type="ack",protocol_version=2,ack});await socket.SendAsync(frame,WebSocketMessageType.Text,true,ct);using var response=await ReceiveAsync(socket,ct);var root=response.RootElement;if(root.GetProperty("protocol_version").GetInt32()!=2||root.GetProperty("type").GetString()!="ack_received"||root.GetProperty("event_id").GetString()!=ack.EventId)throw new InvalidDataException("invalid_ack_receipt");}
    private static async Task<JsonDocument> ReceiveAsync(ClientWebSocket socket,CancellationToken ct){using var memory=new MemoryStream();var buffer=new byte[65536];while(true){var result=await socket.ReceiveAsync(buffer,ct);if(result.MessageType==WebSocketMessageType.Close)throw new IOException("ws_closed");await memory.WriteAsync(buffer.AsMemory(0,result.Count),ct);if(memory.Length>2*1024*1024)throw new InvalidDataException("ws_message_too_large");if(result.EndOfMessage)break;}return JsonDocument.Parse(memory.ToArray());}
    private static string FormatHost(string host)=>host.Contains(':')?$"[{host}]":host;
    public async ValueTask DisposeAsync(){_shutdown.Cancel();var tasks=_running.Values.ToArray();try{await Task.WhenAll(tasks);}catch{} _shutdown.Dispose();}
}
