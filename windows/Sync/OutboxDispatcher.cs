using System.Net.Http.Json;
using System.Net.Http;
using System.Security.Cryptography.X509Certificates;
using System.Net.WebSockets;
using System.Text.Json;
using PurePaste.Crypto;
using PurePaste.Storage;

namespace PurePaste.Sync;

public sealed class OutboxDispatcher : IAsyncDisposable
{
    private readonly SyncStore _store;private readonly PurePasteDatabase _database;private readonly LocalIdentity _identity;private readonly X509Certificate2 _certificate;private readonly DpapiSecretVault _vault;private readonly HubClient? _hub;private readonly LanRouteGenerations _generations;private readonly Func<int> _localPort;private readonly long _generation;private readonly Func<long> _activeGeneration;private readonly string _spaceId;private readonly SemaphoreSlim _wake=new(0,1);private readonly CancellationTokenSource _shutdown=new();private Task? _worker;
    public OutboxDispatcher(SyncStore store,PurePasteDatabase database,LocalIdentity identity,X509Certificate2 certificate,DpapiSecretVault vault,HubClient? hub,LanRouteGenerations generations,Func<int> localPort,long generation,Func<long> activeGeneration,string spaceId){_store=store;_database=database;_identity=identity;_certificate=certificate;_vault=vault;_hub=hub;_generations=generations;_localPort=localPort;_generation=generation;_activeGeneration=activeGeneration;_spaceId=spaceId;}
    public void Start(){_worker??=Task.Run(()=>RunAsync(_shutdown.Token));Signal();}
    public void Signal(){try{_wake.Release();}catch(SemaphoreFullException){}}
    private async Task RunAsync(CancellationToken ct)
    {
        while(!ct.IsCancellationRequested){await _wake.WaitAsync(ct);while(!ct.IsCancellationRequested){EnsureGeneration();var due=await _store.GetDueAsync(_spaceId,100,ct);foreach(var item in due){try{EnsureGeneration();if(!await _store.MarkInFlightAsync(item.OutboxId,item.TargetScope,_spaceId,ct))continue;var ack=item.TargetScope=="hub"?await SendHubAsync(item,ct):await SendPeerAsync(item,ct);EnsureGeneration();await _store.CommitRouteAckAsync(item,ack,ct);}catch(OperationCanceledException)when(ct.IsCancellationRequested){return;}catch(Exception ex){if(_activeGeneration()!=_generation)return;await _store.MarkRetryAsync(item.OutboxId,item.TargetScope,_spaceId,item.Attempts,ex.GetType().Name+":"+ex.Message,ct);ScheduleRetry(item.Attempts,ct);}}if(due.Count<100)break;}}
    }
    private async Task<EventAck> SendHubAsync(PendingDelivery d,CancellationToken ct){if(_hub is null)throw new IOException("hub_not_configured");return await _hub.SendAsync(d,ct);}
    private async Task<EventAck> SendPeerAsync(PendingDelivery d,CancellationToken ct)
    {
        var localPort=_localPort();if(localPort<=0)throw new IOException("lan_disabled");var peerId=d.TargetScope.StartsWith("peer:",StringComparison.Ordinal)?d.TargetScope[5..]:throw new InvalidDataException("invalid_peer_target");var peer=await _store.FindPeerAsync(peerId,ct)??throw new IOException("peer_route_missing");if(string.IsNullOrEmpty(peer.Host)||peer.Port==0)throw new IOException("peer_offline");var generation=_generations.BeginDial(peerId,ct);using var socket=new ClientWebSocket();using var handler=DeviceCertificateStore.CreatePinnedHandler(_certificate,peer.SpkiPin);using var invoker=new HttpMessageInvoker(handler);var state=await _database.GetSyncStateAsync(generation.Token);var timestamp=DateTimeOffset.UtcNow.ToUnixTimeSeconds().ToString();var key=_vault.TryGet(state.SpaceId,state.KeyEpoch,"lan_auth_key")??throw new InvalidDataException("missing_lan_key");socket.Options.SetRequestHeader("X-PurePaste-Protocol","2");socket.Options.SetRequestHeader("X-Device-Id",_identity.DeviceId);socket.Options.SetRequestHeader("X-Space-Id",state.SpaceId);socket.Options.SetRequestHeader("X-Key-Epoch",state.KeyEpoch.ToString());socket.Options.SetRequestHeader("X-Timestamp",timestamp);socket.Options.SetRequestHeader("X-Lan-Port",localPort.ToString());socket.Options.SetRequestHeader("X-Lan-Signature",SyncCrypto.LanHmacSignature("GET","/v2/ws",timestamp,_identity.DeviceId,state.SpaceId,state.KeyEpoch,key));await socket.ConnectAsync(new Uri($"wss://{FormatHost(peer.Host)}:{peer.Port}/v2/ws"),invoker,generation.Token);using var hello=await ReceiveAsync(socket,generation.Token);if(hello.RootElement.GetProperty("type").GetString()!="hello")throw new InvalidDataException("invalid_ws_hello");var frame=JsonSerializer.SerializeToUtf8Bytes(new{type="event",protocol_version=2,record=EventEnvelopeFactory.ToRecord(d,_identity.DeviceId)});await socket.SendAsync(frame,WebSocketMessageType.Text,true,generation.Token);using var response=await ReceiveAsync(socket,generation.Token);var ack=response.RootElement.GetProperty("ack").Deserialize<EventAck>()??throw new InvalidDataException("invalid_peer_ack");if(ack.SenderDeviceId!=_identity.DeviceId)throw new InvalidDataException("ack_sender_mismatch");await socket.CloseAsync(WebSocketCloseStatus.NormalClosure,"committed",generation.Token);return ack;
    }
    private void ScheduleRetry(int attempts,CancellationToken ct){var delays=new[]{2,5,15,30,60,300};_=Task.Run(async()=>{try{await Task.Delay(TimeSpan.FromSeconds(delays[Math.Min(attempts,delays.Length-1)]),ct);Signal();}catch(OperationCanceledException){}},ct);}
    private static string FormatHost(string host)=>host.Contains(':')?$"[{host}]":host;
    private static async Task<JsonDocument> ReceiveAsync(ClientWebSocket socket,CancellationToken ct){using var memory=new MemoryStream();var buffer=new byte[65536];while(true){var result=await socket.ReceiveAsync(buffer,ct);if(result.MessageType==WebSocketMessageType.Close)throw new IOException("ws_closed");await memory.WriteAsync(buffer.AsMemory(0,result.Count),ct);if(memory.Length>2*1024*1024)throw new InvalidDataException("ws_message_too_large");if(result.EndOfMessage)break;}return JsonDocument.Parse(memory.ToArray());}
    private void EnsureGeneration(){if(_activeGeneration()!=_generation)throw new OperationCanceledException("stale_sync_generation");}
    public async ValueTask DisposeAsync(){_shutdown.Cancel();Signal();if(_worker is not null)try{await _worker;}catch(OperationCanceledException){} _wake.Dispose();_shutdown.Dispose();}
}
