using Microsoft.Data.Sqlite;
using PurePaste.Crypto;
using PurePaste.Storage;

namespace PurePaste.Sync;

public sealed class SyncStore
{
    private readonly string _connectionString;
    public SyncStore(PurePasteDatabase database) => _connectionString = database.ConnectionString;

    public async Task<IReadOnlyList<PendingDelivery>> GetDueAsync(string spaceId,int limit, CancellationToken cancellationToken)
    {
        await using var connection = await OpenAsync(cancellationToken); await using var command = connection.CreateCommand();
        command.CommandText = """
            SELECT o.id,d.target_scope,d.attempts,o.event_id,o.space_id,o.key_epoch,o.sender_seq,o.sync_key,o.op_type,o.source_revision,o.created_at,o.envelope,o.envelope_sha256
            FROM sync_outbox o JOIN sync_outbox_deliveries d ON d.outbox_id=o.id
            WHERE o.space_id=$space AND d.state IN ('pending','in_flight') AND (d.next_retry_at IS NULL OR d.next_retry_at <= $now)
            ORDER BY CASE o.lane WHEN 'realtime' THEN 0 WHEN 'meta' THEN 1 ELSE 2 END,o.sender_seq LIMIT $limit;
            """;
        command.Parameters.AddWithValue("$space",spaceId);command.Parameters.AddWithValue("$now",Rfc3339Milliseconds.Now());command.Parameters.AddWithValue("$limit",Math.Clamp(limit,1,100));
        var result=new List<PendingDelivery>();await using var reader=await command.ExecuteReaderAsync(cancellationToken);
        while(await reader.ReadAsync(cancellationToken)) result.Add(new(reader.GetInt64(0),reader.GetString(1),reader.GetInt32(2),reader.GetString(3),reader.GetString(4),reader.GetInt64(5),reader.GetInt64(6),reader.GetString(7),reader.GetString(8),reader.GetString(9),reader.GetString(10),(byte[])reader[11],reader.GetString(12)));
        return result;
    }

    public async Task<bool> MarkInFlightAsync(long id,string target,string spaceId,CancellationToken ct) => await UpdateDeliveryAsync(id,target,spaceId,"in_flight",["pending","in_flight"],null,null,ct);
    public async Task MarkPermanentFailureAsync(long id,string target,string spaceId,string error,CancellationToken ct) => await UpdateDeliveryAsync(id,target,spaceId,"permanent_failure",["in_flight"],null,error,ct);

    public async Task MarkRetryAsync(long id,string target,string spaceId,int attempts,string error,CancellationToken ct)
    {
        var schedule=new[]{2,5,15,30,60,300};var delay=schedule[Math.Min(Math.Max(attempts,0),schedule.Length-1)];
        await using var c=await OpenAsync(ct);await using var command=c.CreateCommand();command.CommandText="UPDATE sync_outbox_deliveries SET state='pending',next_retry_at=$next,last_attempt_at=$now,last_error=$error,updated_at=$now WHERE outbox_id=$id AND target_scope=$target AND state='in_flight' AND EXISTS(SELECT 1 FROM sync_outbox o WHERE o.id=$id AND o.space_id=$space)";
        Add(command,"$next",DateTimeOffset.UtcNow.AddSeconds(delay).ToString(Rfc3339Milliseconds.Format));Add(command,"$now",Rfc3339Milliseconds.Now());Add(command,"$error",error);Add(command,"$id",id);Add(command,"$target",target);Add(command,"$space",spaceId);await command.ExecuteNonQueryAsync(ct);
    }

    public async Task<IReadOnlyList<PeerRoute>> GetPeerRoutesAsync(CancellationToken ct)
    {
        await using var c=await OpenAsync(ct);await using var command=c.CreateCommand();command.CommandText="SELECT device_id,lan_host,lan_port,tls_spki_sha256,authenticated_epoch FROM sync_peers WHERE revoked_at IS NULL AND lan_host IS NOT NULL AND lan_port IS NOT NULL";
        var result=new List<PeerRoute>();await using var r=await command.ExecuteReaderAsync(ct);while(await r.ReadAsync(ct))result.Add(new(r.GetString(0),r.GetString(1),r.GetInt32(2),r.GetString(3),r.GetInt64(4)));return result;
    }

    public async Task RefreshInboundRouteAsync(string deviceId,string host,int port,CancellationToken ct)
    {
        await using var c=await OpenAsync(ct);await using var command=c.CreateCommand();command.CommandText="UPDATE sync_peers SET lan_host=$host,lan_port=$port,last_seen_at=$now WHERE device_id=$id AND revoked_at IS NULL";
        Add(command,"$host",host);Add(command,"$port",port);Add(command,"$now",Rfc3339Milliseconds.Now());Add(command,"$id",deviceId);await command.ExecuteNonQueryAsync(ct);
    }

    public async Task<PeerRoute?> FindPeerAsync(string deviceId,CancellationToken ct)
    {
        await using var c=await OpenAsync(ct);await using var command=c.CreateCommand();command.CommandText="SELECT device_id,COALESCE(lan_host,''),COALESCE(lan_port,0),tls_spki_sha256,authenticated_epoch FROM sync_peers WHERE device_id=$id AND revoked_at IS NULL";Add(command,"$id",deviceId);
        await using var r=await command.ExecuteReaderAsync(ct);return await r.ReadAsync(ct)?new(r.GetString(0),r.GetString(1),r.GetInt32(2),r.GetString(3),r.GetInt64(4)):null;
    }

    public async Task ObserveHubAsync(long observed,long min,CancellationToken ct){await using var c=await OpenAsync(ct);await using var command=c.CreateCommand();command.CommandText="UPDATE sync_state SET hub_observed_latest_seq=MAX(hub_observed_latest_seq,$observed),hub_min_available_seq=MAX(hub_min_available_seq,$min),updated_at=$now WHERE singleton_id=1";Add(command,"$observed",observed);Add(command,"$min",min);Add(command,"$now",Rfc3339Milliseconds.Now());await command.ExecuteNonQueryAsync(ct);}
    public async Task<bool> TryAdvanceHubAppliedAsync(long expectedCurrent,long committedSequence,CancellationToken ct){if(committedSequence<=expectedCurrent)return false;await using var c=await OpenAsync(ct);await using var command=c.CreateCommand();command.CommandText="UPDATE sync_state SET hub_applied_seq=$next,hub_observed_latest_seq=MAX(hub_observed_latest_seq,$next),updated_at=$now WHERE singleton_id=1 AND hub_applied_seq=$expected";Add(command,"$next",committedSequence);Add(command,"$expected",expectedCurrent);Add(command,"$now",Rfc3339Milliseconds.Now());return await command.ExecuteNonQueryAsync(ct)==1;}
    public async Task<long> AdvanceRetentionBoundaryAsync(long minAvailable,CancellationToken ct){var boundary=Math.Max(0,minAvailable);await using var c=await OpenAsync(ct);await using var command=c.CreateCommand();command.CommandText="UPDATE sync_state SET hub_applied_seq=CASE WHEN hub_applied_seq<$boundary THEN $boundary ELSE hub_applied_seq END,hub_min_available_seq=MAX(hub_min_available_seq,$boundary),hub_observed_latest_seq=MAX(hub_observed_latest_seq,$boundary),updated_at=$now WHERE singleton_id=1 RETURNING hub_applied_seq";Add(command,"$boundary",boundary);Add(command,"$now",Rfc3339Milliseconds.Now());return Convert.ToInt64(await command.ExecuteScalarAsync(ct));}

    public async Task UpsertPeerAsync(string id,string name,string platform,string pin,long epoch,CancellationToken ct)
    {
        await using var c=await OpenAsync(ct);await using var tx=await c.BeginTransactionAsync(ct);await using var command=c.CreateCommand();command.Transaction=(SqliteTransaction)tx;command.CommandText="INSERT INTO sync_peers(device_id,device_name,platform,tls_spki_sha256,authenticated_epoch) VALUES($id,$name,$platform,$pin,$epoch) ON CONFLICT(device_id) DO UPDATE SET device_name=excluded.device_name,platform=excluded.platform,tls_spki_sha256=excluded.tls_spki_sha256,authenticated_epoch=excluded.authenticated_epoch,revoked_at=NULL";
        Add(command,"$id",id);Add(command,"$name",name);Add(command,"$platform",platform);Add(command,"$pin",pin);Add(command,"$epoch",epoch);await command.ExecuteNonQueryAsync(ct);await AddPendingRouteAsync(c,(SqliteTransaction)tx,"peer:"+id,ct);await tx.CommitAsync(ct);
    }

    public async Task AddPendingRouteAsync(string target,CancellationToken ct){await using var c=await OpenAsync(ct);await using var tx=await c.BeginTransactionAsync(ct);await AddPendingRouteAsync(c,(SqliteTransaction)tx,target,ct);await tx.CommitAsync(ct);}
    private static async Task AddPendingRouteAsync(SqliteConnection c,SqliteTransaction tx,string target,CancellationToken ct){var now=Rfc3339Milliseconds.Now();await using var command=c.CreateCommand();command.Transaction=tx;command.CommandText="INSERT INTO sync_outbox_deliveries(outbox_id,target_scope,created_at,updated_at) SELECT o.id,$target,$now,$now FROM sync_outbox o JOIN sync_state s ON s.singleton_id=1 AND s.space_id=o.space_id WHERE NOT EXISTS(SELECT 1 FROM sync_outbox_deliveries d WHERE d.outbox_id=o.id AND d.target_scope=$target)";Add(command,"$target",target);Add(command,"$now",now);await command.ExecuteNonQueryAsync(ct);}

    public async Task<BackfillPage> GetLocalBackfillAsync(long after,int limit,string localDeviceId,string spaceId,CancellationToken ct)
    {
        limit=Math.Clamp(limit,1,100);await using var c=await OpenAsync(ct);await using var command=c.CreateCommand();
        command.CommandText="SELECT event_id,space_id,key_epoch,sender_seq,sync_key,op_type,source_revision,created_at,envelope,envelope_sha256 FROM sync_outbox WHERE space_id=$space AND sender_seq>$after ORDER BY sender_seq LIMIT $limit";
        Add(command,"$space",spaceId);Add(command,"$after",after);Add(command,"$limit",limit);var list=new List<BackfillEvent>();await using var r=await command.ExecuteReaderAsync(ct);
        while(await r.ReadAsync(ct)){var seq=r.GetInt64(3);list.Add(new BackfillEvent(seq,new EventRecord(2,1,r.GetString(0),r.GetString(1),r.GetInt64(2),localDeviceId,seq,r.GetString(4),r.GetString(5),r.GetString(6),r.GetString(7),SyncCrypto.Base64Url((byte[])r[8]),r.GetString(9))));}
        await r.DisposeAsync();await using var bounds=c.CreateCommand();bounds.CommandText="SELECT COALESCE(MIN(sender_seq),0),COALESCE(MAX(sender_seq),0) FROM sync_outbox WHERE space_id=$space";Add(bounds,"$space",spaceId);await using var b=await bounds.ExecuteReaderAsync(ct);await b.ReadAsync(ct);var firstRetained=b.GetInt64(0);var latest=b.GetInt64(1);var boundary=firstRetained==0?0:firstRetained-1;var next=list.Count==0?after:list[^1].HubSeq;return new BackfillPage(2,list,next,next<latest,latest,boundary,after<boundary);
    }

    public async Task<long> GetLanCursorAsync(string peerId,CancellationToken ct){await using var c=await OpenAsync(ct);await using var command=c.CreateCommand();command.CommandText="SELECT last_lan_cursor FROM sync_peers WHERE device_id=$peer AND revoked_at IS NULL";Add(command,"$peer",peerId);var value=await command.ExecuteScalarAsync(ct);return value is null?throw new InvalidDataException("peer_unknown"):Convert.ToInt64(value);}
    public async Task<long> AdvanceLanRetentionBoundaryAsync(string peerId,long minAvailable,CancellationToken ct){var boundary=Math.Max(0,minAvailable);await using var c=await OpenAsync(ct);await using var command=c.CreateCommand();command.CommandText="UPDATE sync_peers SET last_lan_cursor=MAX(last_lan_cursor,$boundary),last_seen_at=$now WHERE device_id=$peer AND revoked_at IS NULL RETURNING last_lan_cursor";Add(command,"$boundary",boundary);Add(command,"$now",Rfc3339Milliseconds.Now());Add(command,"$peer",peerId);var value=await command.ExecuteScalarAsync(ct);return value is null?throw new InvalidDataException("peer_unknown"):Convert.ToInt64(value);}
    public async Task<bool> TryAdvanceLanCursorAsync(string peerId,long expected,long next,CancellationToken ct){if(next!=expected+1)return false;await using var c=await OpenAsync(ct);await using var command=c.CreateCommand();command.CommandText="UPDATE sync_peers SET last_lan_cursor=$next,last_seen_at=$now WHERE device_id=$peer AND revoked_at IS NULL AND last_lan_cursor=$expected";Add(command,"$next",next);Add(command,"$now",Rfc3339Milliseconds.Now());Add(command,"$peer",peerId);Add(command,"$expected",expected);return await command.ExecuteNonQueryAsync(ct)==1;}

    public async Task CommitRouteAckAsync(PendingDelivery original,EventAck ack,CancellationToken ct)
    {
        ValidateAckIdentity(original,ack);await using var c=await OpenAsync(ct);await using var tx=await c.BeginTransactionAsync(ct);var now=Rfc3339Milliseconds.Now();await using(var delivery=c.CreateCommand()){delivery.Transaction=(SqliteTransaction)tx;delivery.CommandText="UPDATE sync_outbox_deliveries SET state='acked',ack_reference=$ref,acked_at=$now,last_error=NULL,next_retry_at=NULL,updated_at=$now WHERE outbox_id=$id AND target_scope=$target AND state IN ('pending','in_flight') AND EXISTS(SELECT 1 FROM sync_outbox o WHERE o.id=$id AND o.space_id=$space)";Add(delivery,"$ref",ack.HubSeq?.ToString()??ack.EventId);Add(delivery,"$now",now);Add(delivery,"$id",original.OutboxId);Add(delivery,"$target",original.TargetScope);Add(delivery,"$space",original.SpaceId);if(await delivery.ExecuteNonQueryAsync(ct)!=1)throw new InvalidOperationException("ack_route_missing");}
        if(original.OpType is not("upsert_group" or "delete_group")){await EnsureFactsAsync(c,(SqliteTransaction)tx,original,now,ct);if(ack.Route=="hub_ingest"){await using var fact=c.CreateCommand();fact.Transaction=(SqliteTransaction)tx;fact.CommandText="UPDATE sync_item_facts SET hub_acked_seq=$seq,updated_at=$now WHERE space_id=$space AND key_epoch=$epoch AND sync_key=$key";Add(fact,"$seq",ack.HubSeq);Add(fact,"$now",now);Add(fact,"$space",original.SpaceId);Add(fact,"$epoch",original.KeyEpoch);Add(fact,"$key",original.SyncKey);await fact.ExecuteNonQueryAsync(ct);}else if(ack.Route=="peer_lan"){var peer=original.TargetScope[5..];if(ack.PeerDeviceId!=peer)throw new InvalidDataException("ack_peer_mismatch");await using var fact=c.CreateCommand();fact.Transaction=(SqliteTransaction)tx;fact.CommandText="INSERT INTO sync_item_peer_facts(space_id,key_epoch,sync_key,peer_device_id,lan_acked_sender_seq,updated_at) VALUES($space,$epoch,$key,$peer,$seq,$now) ON CONFLICT(space_id,key_epoch,sync_key,peer_device_id) DO UPDATE SET lan_acked_sender_seq=MAX(COALESCE(sync_item_peer_facts.lan_acked_sender_seq,0),excluded.lan_acked_sender_seq),updated_at=excluded.updated_at";Add(fact,"$space",original.SpaceId);Add(fact,"$epoch",original.KeyEpoch);Add(fact,"$key",original.SyncKey);Add(fact,"$peer",peer);Add(fact,"$seq",original.SenderSeq);Add(fact,"$now",now);await fact.ExecuteNonQueryAsync(ct);}}await tx.CommitAsync(ct);
    }

    public async Task CommitHubApplyAckAsync(EventAck ack,CancellationToken ct)
    {
        if(ack.Route!="hub_apply"||ack.HubSeq is null||ack.PeerDeviceId is null)throw new InvalidDataException("invalid_ack");await using var c=await OpenAsync(ct);await using var tx=await c.BeginTransactionAsync(ct);await using var find=c.CreateCommand();find.Transaction=(SqliteTransaction)tx;find.CommandText="SELECT id,space_id,key_epoch,sender_seq,sync_key,op_type,source_revision,created_at,envelope,envelope_sha256 FROM sync_outbox WHERE event_id=$event";Add(find,"$event",ack.EventId);await using var r=await find.ExecuteReaderAsync(ct);if(!await r.ReadAsync(ct))throw new InvalidDataException("ack_event_unknown");var original=new PendingDelivery(r.GetInt64(0),"hub",0,ack.EventId,r.GetString(1),r.GetInt64(2),r.GetInt64(3),r.GetString(4),r.GetString(5),r.GetString(6),r.GetString(7),(byte[])r[8],r.GetString(9));ValidateAckIdentity(original,ack);await r.DisposeAsync();if(original.OpType is not("upsert_group" or "delete_group")){var now=Rfc3339Milliseconds.Now();await EnsureFactsAsync(c,(SqliteTransaction)tx,original,now,ct);await using var fact=c.CreateCommand();fact.Transaction=(SqliteTransaction)tx;fact.CommandText="INSERT INTO sync_item_peer_facts(space_id,key_epoch,sync_key,peer_device_id,hub_applied_sender_seq,hub_applied_hub_seq,updated_at) VALUES($space,$epoch,$key,$peer,$sender,$hub,$now) ON CONFLICT(space_id,key_epoch,sync_key,peer_device_id) DO UPDATE SET hub_applied_sender_seq=MAX(COALESCE(sync_item_peer_facts.hub_applied_sender_seq,0),excluded.hub_applied_sender_seq),hub_applied_hub_seq=MAX(COALESCE(sync_item_peer_facts.hub_applied_hub_seq,0),excluded.hub_applied_hub_seq),updated_at=excluded.updated_at";Add(fact,"$space",original.SpaceId);Add(fact,"$epoch",original.KeyEpoch);Add(fact,"$key",original.SyncKey);Add(fact,"$peer",ack.PeerDeviceId);Add(fact,"$sender",original.SenderSeq);Add(fact,"$hub",ack.HubSeq);Add(fact,"$now",now);await fact.ExecuteNonQueryAsync(ct);}await tx.CommitAsync(ct);
    }

    public async Task CommitPeerBackfillAckAsync(string authenticatedPeer,EventAck ack,CancellationToken ct)
    {
        if(ack.Route!="peer_lan"||ack.PeerDeviceId!=authenticatedPeer||ack.HubSeq is not null)throw new InvalidDataException("ack_route_mismatch");
        await using var c=await OpenAsync(ct);await using var command=c.CreateCommand();command.CommandText="SELECT o.id,d.attempts,o.space_id,o.key_epoch,o.sender_seq,o.sync_key,o.op_type,o.source_revision,o.created_at,o.envelope,o.envelope_sha256 FROM sync_outbox o JOIN sync_outbox_deliveries d ON d.outbox_id=o.id AND d.target_scope=$target WHERE o.event_id=$event";Add(command,"$target","peer:"+authenticatedPeer);Add(command,"$event",ack.EventId);await using var r=await command.ExecuteReaderAsync(ct);if(!await r.ReadAsync(ct))throw new InvalidDataException("ack_event_unknown");var original=new PendingDelivery(r.GetInt64(0),"peer:"+authenticatedPeer,r.GetInt32(1),ack.EventId,r.GetString(2),r.GetInt64(3),r.GetInt64(4),r.GetString(5),r.GetString(6),r.GetString(7),r.GetString(8),(byte[])r[9],r.GetString(10));await r.DisposeAsync();await c.CloseAsync();await CommitRouteAckAsync(original,ack,ct);
    }

    public async Task MarkItemErrorAsync(string space,long epoch,string syncKey,string error,CancellationToken ct){await using var c=await OpenAsync(ct);await using var command=c.CreateCommand();command.CommandText="INSERT INTO sync_item_facts(space_id,key_epoch,sync_key,last_error,updated_at) VALUES($space,$epoch,$key,$error,$now) ON CONFLICT(space_id,key_epoch,sync_key) DO UPDATE SET last_error=excluded.last_error,updated_at=excluded.updated_at";Add(command,"$space",space);Add(command,"$epoch",epoch);Add(command,"$key",syncKey);Add(command,"$error",error);Add(command,"$now",Rfc3339Milliseconds.Now());await command.ExecuteNonQueryAsync(ct);}

    private static void ValidateAckIdentity(PendingDelivery o,EventAck a){if(a.ProtocolVersion!=2||a.EventId!=o.EventId||a.SenderSeq!=o.SenderSeq||a.SyncKey!=o.SyncKey||a.SourceRevision!=o.SourceRevision||a.SenderDeviceId.Length!=36||a.Status is not("committed" or "already_committed"))throw new InvalidDataException("ack_identity_mismatch");Rfc3339Milliseconds.Require(a.CommittedAt);if(o.TargetScope=="hub"&&(a.Route!="hub_ingest"||a.HubSeq is null||a.PeerDeviceId is not null))throw new InvalidDataException("ack_route_mismatch");if(o.TargetScope.StartsWith("peer:")&&(a.Route!="peer_lan"||a.HubSeq is not null||a.PeerDeviceId is null))throw new InvalidDataException("ack_route_mismatch");}
    private static async Task EnsureFactsAsync(SqliteConnection c,SqliteTransaction tx,PendingDelivery o,string now,CancellationToken ct){await using var command=c.CreateCommand();command.Transaction=tx;command.CommandText="INSERT INTO sync_item_facts(space_id,key_epoch,sync_key,updated_at) VALUES($space,$epoch,$key,$now) ON CONFLICT(space_id,key_epoch,sync_key) DO NOTHING";Add(command,"$space",o.SpaceId);Add(command,"$epoch",o.KeyEpoch);Add(command,"$key",o.SyncKey);Add(command,"$now",now);await command.ExecuteNonQueryAsync(ct);}

    private async Task<bool> UpdateDeliveryAsync(long id,string target,string spaceId,string state,IReadOnlyList<string> expectedStates,string? ack,string? error,CancellationToken ct)
    {
        await using var c=await OpenAsync(ct);await using var command=c.CreateCommand();var now=Rfc3339Milliseconds.Now();command.CommandText=$"UPDATE sync_outbox_deliveries SET state=$state,attempts=attempts+CASE WHEN $state='in_flight' THEN 1 ELSE 0 END,last_attempt_at=CASE WHEN $state='in_flight' THEN $now ELSE last_attempt_at END,ack_reference=$ack,acked_at=CASE WHEN $state='acked' THEN $now ELSE NULL END,last_error=$error,next_retry_at=NULL,updated_at=$now WHERE outbox_id=$id AND target_scope=$target AND state IN ({string.Join(',',expectedStates.Select((_,i)=>'$'+"expected"+i))}) AND EXISTS(SELECT 1 FROM sync_outbox o WHERE o.id=$id AND o.space_id=$space)";
        Add(command,"$state",state);Add(command,"$now",now);Add(command,"$ack",ack);Add(command,"$error",error);Add(command,"$id",id);Add(command,"$target",target);Add(command,"$space",spaceId);for(var i=0;i<expectedStates.Count;i++)Add(command,"$expected"+i,expectedStates[i]);return await command.ExecuteNonQueryAsync(ct)==1;
    }

    private async Task<SqliteConnection> OpenAsync(CancellationToken ct){var c=new SqliteConnection(_connectionString);await c.OpenAsync(ct);return c;}
    private static void Add(SqliteCommand c,string n,object? v)=>c.Parameters.AddWithValue(n,v??DBNull.Value);
}

public sealed class LanRouteGenerations
{
    private sealed record State(long Generation,CancellationTokenSource Cancellation);
    private readonly Dictionary<string,State> _states=new(StringComparer.Ordinal);private readonly object _gate=new();
    public (long Generation,CancellationToken Token) BeginDial(string peerId,CancellationToken outer)
    {
        lock(_gate){if(_states.Remove(peerId,out var old))old.Cancellation.Cancel();var c=CancellationTokenSource.CreateLinkedTokenSource(outer);var g=(old?.Generation??0)+1;_states[peerId]=new(g,c);return(g,c.Token);}
    }
    public void InboundAuthenticated(string peerId){lock(_gate){if(_states.Remove(peerId,out var old))old.Cancellation.Cancel();}}
}
