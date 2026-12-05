using System.Reflection;
using System.Text;
using System.Text.Json;
using Microsoft.Data.Sqlite;
using PurePaste.Crypto;

namespace PurePaste.Storage;

public sealed class PurePasteDatabase : IAsyncDisposable
{
    private readonly string _connectionString;
    private readonly SemaphoreSlim _writer = new(1, 1);

    public PurePasteDatabase(string databasePath)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(databasePath)!);
        _connectionString = new SqliteConnectionStringBuilder
        {
            DataSource = databasePath, Mode = SqliteOpenMode.ReadWriteCreate,
            Cache = SqliteCacheMode.Shared, Pooling = true, DefaultTimeout = 5
        }.ToString();
    }

    internal string ConnectionString => _connectionString;

    public async Task InitializeAsync(CancellationToken cancellationToken = default)
    {
        SQLitePCL.Batteries_V2.Init();
        await _writer.WaitAsync(cancellationToken);
        try
        {
            await using var connection = await OpenAsync(cancellationToken);
            await using var resource = Assembly.GetExecutingAssembly().GetManifestResourceStream("PurePaste.Storage.schema.sql")
                ?? throw new InvalidOperationException("缺少嵌入的权威 schema.sql");
            using var reader = new StreamReader(resource, Encoding.UTF8, true);
            var schema = await reader.ReadToEndAsync(cancellationToken);
            await ExecuteAsync(connection, null, schema, cancellationToken);
            await using var command = connection.CreateCommand();
            command.CommandText = """
                INSERT INTO sync_state(singleton_id, updated_at)
                VALUES (1, $now)
                ON CONFLICT(singleton_id) DO NOTHING;
                """;
            command.Parameters.AddWithValue("$now", Rfc3339Milliseconds.Now());
            await command.ExecuteNonQueryAsync(cancellationToken);
        }
        finally { _writer.Release(); }
    }

    public async Task<SyncState> GetSyncStateAsync(CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = "SELECT space_id,space_name,key_epoch,sender_seq_high_water,hub_observed_latest_seq,hub_applied_seq,hub_min_available_seq,storage_generation FROM sync_state WHERE singleton_id=1";
        await using var row = await command.ExecuteReaderAsync(cancellationToken);
        if (!await row.ReadAsync(cancellationToken)) throw new InvalidOperationException("sync_state missing");
        return new SyncState(row.GetString(0), row.GetString(1), row.GetInt64(2), row.GetInt64(3), row.GetInt64(4), row.GetInt64(5), row.GetInt64(6), row.GetInt64(7));
    }

    public async Task<bool> StoreCaptureAsync(ClipboardItemDraft item, Func<long, PendingOutboxEvent?>? createOutbox, PendingBlobTransfer? blobTransfer = null, bool allowSensitiveSync = false, CancellationToken cancellationToken = default)
    {
        await _writer.WaitAsync(cancellationToken);
        try
        {
            await using var connection = await OpenAsync(cancellationToken);
            await using var transaction = await connection.BeginTransactionAsync(cancellationToken);
            if (item.SourceAppId is not null) await EnsureSourceAppAsync(connection, (SqliteTransaction)transaction, item.SourceAppId, item.CreatedAt, cancellationToken);
            await using (var command = connection.CreateCommand())
            {
                command.Transaction = (SqliteTransaction)transaction;
                command.CommandText = """
                    INSERT INTO clipboard_items(
                      id,sync_key,kind,sub_kind,source_app_id,source_revision,content_device_id,content_device_name,updated_by_device_id,
                      content,rich_content,content_hash,perceptual_hash,summary,text_char_count,search_text,file_types,size_bytes,width,height,
                      is_sensitive,platform,created_at,updated_at,meta_updated_at)
                    VALUES($id,$id,$kind,$sub,$app,$revision,$device,$deviceName,$device,$content,$rich,$hash,$phash,$summary,$chars,$search,$types,$size,$width,$height,$sensitive,'windows',$now,$now,$now)
                    ON CONFLICT(sync_key) DO NOTHING;
                    """;
                Add(command, "$id", item.Id); Add(command, "$kind", item.Kind); Add(command, "$sub", item.SubKind);
                Add(command, "$app", item.SourceAppId); Add(command, "$revision", item.SourceRevision); Add(command, "$device", item.ContentDeviceId);
                Add(command, "$deviceName", item.ContentDeviceName); Add(command, "$content", item.Content); Add(command, "$rich", item.RichContent);
                Add(command, "$hash", item.ContentHash); Add(command, "$phash", item.PerceptualHash); Add(command, "$summary", item.Summary);
                Add(command, "$chars", item.Kind == "text" ? item.Content.EnumerateRunes().Count() : null); Add(command, "$search", item.SearchText);
                Add(command, "$types", item.FileTypes); Add(command, "$size", item.SizeBytes); Add(command, "$width", item.Width); Add(command, "$height", item.Height);
                Add(command, "$sensitive", item.IsSensitive ? 1 : 0); Add(command, "$now", item.CreatedAt);
                if (await command.ExecuteNonQueryAsync(cancellationToken) == 0) { await transaction.RollbackAsync(cancellationToken); return false; }
            }

            if (createOutbox is not null && (!item.IsSensitive || allowSensitiveSync))
            {
                try{var proposedSeq=await PeekNextSenderSequenceAsync(connection,(SqliteTransaction)transaction,cancellationToken);var outbox = createOutbox(proposedSeq);if (outbox is not null){var senderSeq=await AllocateSenderSequenceAsync(connection,(SqliteTransaction)transaction,cancellationToken);if(senderSeq!=proposedSeq)throw new InvalidOperationException("sender_seq_race");await InsertOutboxAsync(connection, (SqliteTransaction)transaction, item.Id, item.SourceRevision, senderSeq, outbox, item.CreatedAt, cancellationToken);}}
                catch(PurePaste.Sync.EventPreparationException ex){await using var failure=connection.CreateCommand();failure.Transaction=(SqliteTransaction)transaction;failure.CommandText="INSERT INTO sync_item_facts(space_id,key_epoch,sync_key,last_error,updated_at) SELECT space_id,key_epoch,$key,$error,$now FROM sync_state WHERE singleton_id=1 ON CONFLICT(space_id,key_epoch,sync_key) DO UPDATE SET last_error=excluded.last_error,updated_at=excluded.updated_at";Add(failure,"$key",item.Id);Add(failure,"$error",ex.Code);Add(failure,"$now",item.CreatedAt);await failure.ExecuteNonQueryAsync(cancellationToken);}
            }
            if(blobTransfer is not null)await InsertBlobTransferAsync(connection,(SqliteTransaction)transaction,blobTransfer,cancellationToken);
            await transaction.CommitAsync(cancellationToken);return true;
        }
        finally { _writer.Release(); }
    }

    public async Task<IReadOnlyList<ClipboardListItem>> QueryListAsync(string? query, int limit = 100, int offset = 0, CancellationToken cancellationToken = default)
    {
        limit = Math.Clamp(limit, 1, 500); offset = Math.Max(offset, 0);
        var tokens = Tokenize(query);
        var useFts = tokens.Count > 0 && tokens.All(t => t.EnumerateRunes().Count() >= 3);
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        var projection = "i.id,i.sync_key,i.kind,i.sub_kind,COALESCE(i.summary,''),i.source_app_id,i.content_device_name,i.size_bytes,i.width,i.height,i.thumbnail_file,i.use_count,i.is_favorite,i.is_pinned,i.is_sensitive,i.note,i.updated_at,i.meta_updated_at,i.deleted_at";
        if (tokens.Count == 0)
        {
            command.CommandText = $"SELECT {projection} FROM clipboard_items i WHERE i.deleted_at IS NULL ORDER BY i.is_pinned DESC,i.updated_at DESC,i.id DESC LIMIT $limit OFFSET $offset";
        }
        else if (useFts)
        {
            command.CommandText = $"SELECT {projection} FROM clipboard_items i JOIN clipboard_items_fts f ON f.sync_key=i.sync_key WHERE i.deleted_at IS NULL AND clipboard_items_fts MATCH $query ORDER BY i.is_pinned DESC,i.updated_at DESC,i.id DESC LIMIT $limit OFFSET $offset";
            command.Parameters.AddWithValue("$query", string.Join(" AND ", tokens.Select(t => $"\"{t.Replace("\"", "\"\"")}\"")));
        }
        else
        {
            command.CommandText = $"SELECT {projection} FROM clipboard_items i WHERE i.deleted_at IS NULL AND (COALESCE(i.search_text,'') LIKE $query ESCAPE '\\' OR COALESCE(i.note,'') LIKE $query ESCAPE '\\') ORDER BY i.is_pinned DESC,i.updated_at DESC,i.id DESC LIMIT $limit OFFSET $offset";
            command.Parameters.AddWithValue("$query", "%" + EscapeLike(string.Join(' ', tokens)) + "%");
        }
        command.Parameters.AddWithValue("$limit", limit); command.Parameters.AddWithValue("$offset", offset);
        var result = new List<ClipboardListItem>();
        await using var reader = await command.ExecuteReaderAsync(cancellationToken);
        while (await reader.ReadAsync(cancellationToken)) result.Add(ReadListItem(reader));
        return result;
    }

    public async Task<(string Content, string? RichContent, string Kind, string? SubKind)?> GetContentAsync(string id, CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = "SELECT content,rich_content,kind,sub_kind FROM clipboard_items WHERE id=$id AND deleted_at IS NULL";
        command.Parameters.AddWithValue("$id", id);
        await using var reader = await command.ExecuteReaderAsync(cancellationToken);
        if (!await reader.ReadAsync(cancellationToken)) return null;
        return (reader.GetString(0), reader.IsDBNull(1) ? null : reader.GetString(1), reader.GetString(2), reader.IsDBNull(3) ? null : reader.GetString(3));
    }

    public async Task<bool> SoftDeleteAsync(string id,string deviceId,bool deleteFavoriteItems,bool onlyInFavoriteGroup,bool currentScopeIsFavorite,Func<string,long,string,PendingOutboxEvent>? createOutbox=null,CancellationToken cancellationToken=default)
    {
        await _writer.WaitAsync(cancellationToken);
        try
        {
            await using var connection = await OpenAsync(cancellationToken);
            await using var transaction=await connection.BeginTransactionAsync(cancellationToken);await using var command = connection.CreateCommand();command.Transaction=(SqliteTransaction)transaction;
            var now = Rfc3339Milliseconds.Now();
            command.CommandText = """
                UPDATE clipboard_items SET deleted_at=$now,meta_updated_at=$now,updated_by_device_id=$device
                WHERE id=$id AND deleted_at IS NULL
                  AND (is_favorite=0 OR ($deleteFavorites=1 AND ($onlyFavoriteScope=0 OR $favoriteScope=1)));
                """;
            Add(command, "$now", now); Add(command, "$device", deviceId); Add(command, "$id", id);
            Add(command, "$deleteFavorites", deleteFavoriteItems ? 1 : 0); Add(command, "$onlyFavoriteScope", onlyInFavoriteGroup ? 1 : 0);
            Add(command, "$favoriteScope", currentScopeIsFavorite ? 1 : 0);
            if(await command.ExecuteNonQueryAsync(cancellationToken)!=1){await transaction.RollbackAsync(cancellationToken);return false;}
            if(createOutbox is not null&&await HasRemoteDeleteEvidenceAsync(connection,(SqliteTransaction)transaction,id,deviceId,cancellationToken)){var revision=await ReadSourceRevisionAsync(connection,(SqliteTransaction)transaction,id,cancellationToken);var seq=await AllocateSenderSequenceAsync(connection,(SqliteTransaction)transaction,cancellationToken);var outbox=createOutbox(revision,seq,now);await InsertOutboxAsync(connection,(SqliteTransaction)transaction,id,revision,seq,outbox,now,cancellationToken);}await transaction.CommitAsync(cancellationToken);return true;
        }
        finally { _writer.Release(); }
    }

    public async Task<bool> UpdateMetadataAsync(string syncKey,string deviceId,IReadOnlyDictionary<string,object?> changes,bool allowSensitiveSync,Func<string,long,string,PendingOutboxEvent> createOutbox,CancellationToken ct=default)
    {
        if(changes.Count==0||changes.Keys.Any(k=>k is not("group_id" or "is_favorite" or "is_pinned" or "is_sensitive" or "note")))throw new ArgumentException("invalid metadata changes");await _writer.WaitAsync(ct);
        try{await using var c=await OpenAsync(ct);await using var tx=await c.BeginTransactionAsync(ct);var now=Rfc3339Milliseconds.Now();var sensitive=await IsSensitiveAsync(c,(SqliteTransaction)tx,syncKey,ct);var assignments=string.Join(',',changes.Keys.Select(k=>$"{k}=${k}"));await using var update=c.CreateCommand();update.Transaction=(SqliteTransaction)tx;update.CommandText=$"UPDATE clipboard_items SET {assignments},updated_by_device_id=$device,meta_updated_at=$now WHERE sync_key=$key AND deleted_at IS NULL";foreach(var change in changes)Add(update,"$"+change.Key,change.Value);Add(update,"$device",deviceId);Add(update,"$now",now);Add(update,"$key",syncKey);if(await update.ExecuteNonQueryAsync(ct)!=1){await tx.RollbackAsync(ct);return false;}if(!sensitive||allowSensitiveSync){var revision=await ReadSourceRevisionAsync(c,(SqliteTransaction)tx,syncKey,ct);var seq=await AllocateSenderSequenceAsync(c,(SqliteTransaction)tx,ct);var outbox=createOutbox(revision,seq,now);await InsertOutboxAsync(c,(SqliteTransaction)tx,syncKey,revision,seq,outbox,now,ct);}await tx.CommitAsync(ct);return true;}finally{_writer.Release();}
    }

    public async Task UpsertGroupAsync(GroupPayload group,Func<long,string,PendingOutboxEvent> createOutbox,CancellationToken ct=default)
    {
        await _writer.WaitAsync(ct);try{await using var c=await OpenAsync(ct);await using var tx=await c.BeginTransactionAsync(ct);await using var command=c.CreateCommand();command.Transaction=(SqliteTransaction)tx;command.CommandText="INSERT INTO clipboard_groups(id,name,icon,is_hidden,sort_order,created_at,updated_at,deleted_at) VALUES($id,$name,$icon,$hidden,$sort,$created,$updated,$deleted) ON CONFLICT(id) DO UPDATE SET name=excluded.name,icon=excluded.icon,is_hidden=excluded.is_hidden,sort_order=excluded.sort_order,updated_at=excluded.updated_at,deleted_at=excluded.deleted_at";Add(command,"$id",group.Id);Add(command,"$name",group.Name);Add(command,"$icon",group.Icon);Add(command,"$hidden",group.IsHidden?1:0);Add(command,"$sort",group.SortOrder);Add(command,"$created",group.CreatedAt);Add(command,"$updated",group.UpdatedAt);Add(command,"$deleted",group.DeletedAt);await command.ExecuteNonQueryAsync(ct);var seq=await AllocateSenderSequenceAsync(c,(SqliteTransaction)tx,ct);var outbox=createOutbox(seq,group.UpdatedAt);await InsertOutboxAsync(c,(SqliteTransaction)tx,group.Id,outbox.SourceRevision,seq,outbox,group.UpdatedAt,ct);await tx.CommitAsync(ct);}finally{_writer.Release();}
    }

    public async Task<bool> DeleteGroupAsync(string groupId,Func<GroupPayload,long,string,PendingOutboxEvent> createOutbox,CancellationToken ct=default)
    {
        await _writer.WaitAsync(ct);try{await using var c=await OpenAsync(ct);await using var tx=await c.BeginTransactionAsync(ct);var now=Rfc3339Milliseconds.Now();await using var command=c.CreateCommand();command.Transaction=(SqliteTransaction)tx;command.CommandText="UPDATE clipboard_groups SET deleted_at=$now,updated_at=$now WHERE id=$id AND deleted_at IS NULL RETURNING id,name,icon,is_hidden,sort_order,created_at,updated_at,deleted_at";Add(command,"$now",now);Add(command,"$id",groupId);await using var row=await command.ExecuteReaderAsync(ct);if(!await row.ReadAsync(ct)){await tx.RollbackAsync(ct);return false;}var tombstone=new GroupPayload(row.GetString(0),row.GetString(1),row.GetString(2),row.GetBoolean(3),row.GetInt32(4),row.GetString(5),row.GetString(6),row.GetString(7));await row.DisposeAsync();var seq=await AllocateSenderSequenceAsync(c,(SqliteTransaction)tx,ct);var revision=Uuid7.NewString();var outbox=createOutbox(tombstone,seq,revision);await InsertOutboxAsync(c,(SqliteTransaction)tx,groupId,revision,seq,outbox,now,ct);await tx.CommitAsync(ct);return true;}finally{_writer.Release();}
    }

    public async Task<bool> CommitThumbnailAsync(string syncKey, string sourceRevision, string relativeFile, int width, int height, CancellationToken cancellationToken = default)
    {
        await _writer.WaitAsync(cancellationToken);
        try
        {
            await using var connection = await OpenAsync(cancellationToken);
            await using var command = connection.CreateCommand();
            command.CommandText = "UPDATE clipboard_items SET thumbnail_file=$file,width=COALESCE(width,$width),height=COALESCE(height,$height) WHERE sync_key=$key AND source_revision=$revision AND deleted_at IS NULL";
            Add(command, "$file", relativeFile); Add(command, "$width", width); Add(command, "$height", height); Add(command, "$key", syncKey); Add(command, "$revision", sourceRevision);
            return await command.ExecuteNonQueryAsync(cancellationToken) == 1;
        }
        finally { _writer.Release(); }
    }

    public async Task<InboundCommitResult> ApplyInboundAsync(EventRecord record,EventPayload payload,long? hubSeq,CancellationToken cancellationToken=default)
    {
        await _writer.WaitAsync(cancellationToken);
        try
        {
            await using var connection = await OpenAsync(cancellationToken);
            await using var transaction = await connection.BeginTransactionAsync(cancellationToken);
            var replay = await ReadReceiptAsync(connection, (SqliteTransaction)transaction, record, cancellationToken);
            if (replay is not null)
            {
                await transaction.RollbackAsync(cancellationToken);
                return replay.Value ? InboundCommitResult.IdempotentReplay : InboundCommitResult.SenderSequenceConflict;
            }
            var lwwApplied=payload switch
            {
                UpsertItemPayload upsert=>await ApplyItemLwwAsync(connection,(SqliteTransaction)transaction,record,upsert.Item,cancellationToken),
                UpdateMetaPayload meta=>await ApplyMetaLwwAsync(connection,(SqliteTransaction)transaction,record.SyncKey,meta,cancellationToken),
                LegacyUpdateMetaPayload meta=>await ApplyMetaLwwAsync(connection,(SqliteTransaction)transaction,record.SyncKey,meta.UpdatedByDeviceId,meta.MetaUpdatedAt,meta.Changes,cancellationToken),
                DeleteItemPayload deleted=>await ApplyDeleteLwwAsync(connection,(SqliteTransaction)transaction,record.SyncKey,deleted,cancellationToken),
                UpsertGroupPayload group=>await ApplyGroupLwwAsync(connection,(SqliteTransaction)transaction,group.Group,cancellationToken),
                DeleteGroupPayload groupDelete=>await ApplyGroupDeleteAsync(connection,(SqliteTransaction)transaction,record.SyncKey,groupDelete,cancellationToken),
                LegacyDeleteGroupPayload groupDelete=>await ApplyLegacyGroupDeleteAsync(connection,(SqliteTransaction)transaction,record.SyncKey,groupDelete,cancellationToken),
                _=>throw new InvalidDataException("invalid_event_payload")
            };
            await using (var receipt = connection.CreateCommand())
            {
                receipt.Transaction = (SqliteTransaction)transaction;
                receipt.CommandText = "INSERT INTO sync_inbound_receipts(space_id,sender_device_id,sender_seq,key_epoch,event_id,envelope_sha256,committed_at) VALUES($space,$sender,$seq,$epoch,$event,$hash,$now)";
                Add(receipt, "$space", record.SpaceId); Add(receipt, "$sender", record.SenderDeviceId); Add(receipt, "$seq", record.SenderSeq); Add(receipt, "$epoch", record.KeyEpoch);
                Add(receipt, "$event", record.EventId); Add(receipt, "$hash", record.EnvelopeSha256); Add(receipt, "$now", Rfc3339Milliseconds.Now());
                await receipt.ExecuteNonQueryAsync(cancellationToken);
            }
            await EnsureItemFactsAsync(connection,(SqliteTransaction)transaction,record,cancellationToken);
            if(payload is UpsertItemPayload{Item.Blob:not null} blobPayload)await InsertInboundBlobTransferAsync(connection,(SqliteTransaction)transaction,record,blobPayload.Item.Blob,hubSeq is null?"lan":"hub",cancellationToken);
            await transaction.CommitAsync(cancellationToken);
            return lwwApplied ? InboundCommitResult.Committed : InboundCommitResult.LwwIgnored;
        }
        catch (SqliteException ex) when (ex.SqliteErrorCode == 19)
        {
            return InboundCommitResult.SenderSequenceConflict;
        }
        finally { _writer.Release(); }
    }

    public async Task AtomicSwitchSpaceAsync(string spaceId, string spaceName, long keyEpoch, CancellationToken cancellationToken = default)
    {
        await _writer.WaitAsync(cancellationToken);
        try
        {
            await using var connection = await OpenAsync(cancellationToken);
            await using var transaction = await connection.BeginTransactionAsync(cancellationToken);
            await ExecuteAsync(connection, (SqliteTransaction)transaction, "UPDATE sync_outbox_deliveries SET state='cancelled',next_retry_at=NULL,updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now') WHERE state IN ('pending','in_flight'); DELETE FROM sync_peers;", cancellationToken);
            await using var command = connection.CreateCommand(); command.Transaction = (SqliteTransaction)transaction;
            command.CommandText = "UPDATE sync_state SET space_id=$space,space_name=$name,key_epoch=$epoch,hub_observed_latest_seq=0,hub_applied_seq=0,hub_min_available_seq=0,storage_generation=storage_generation+1,updated_at=$now WHERE singleton_id=1";
            Add(command, "$space", spaceId); Add(command, "$name", spaceName); Add(command, "$epoch", keyEpoch); Add(command, "$now", Rfc3339Milliseconds.Now());
            await command.ExecuteNonQueryAsync(cancellationToken); await transaction.CommitAsync(cancellationToken);
        }
        finally { _writer.Release(); }
    }

    public async Task RotateEpochAsync(long fromEpoch, long toEpoch, CancellationToken cancellationToken = default)
    {
        await _writer.WaitAsync(cancellationToken);
        try
        {
            await using var connection = await OpenAsync(cancellationToken);
            await using var transaction=await connection.BeginTransactionAsync(cancellationToken);await using var command = connection.CreateCommand();command.Transaction=(SqliteTransaction)transaction;
            command.CommandText = "UPDATE sync_state SET key_epoch=$to,storage_generation=storage_generation+1,updated_at=$now WHERE singleton_id=1 AND key_epoch=$from";
            Add(command, "$to", toEpoch); Add(command, "$from", fromEpoch); Add(command, "$now", Rfc3339Milliseconds.Now());
            if (await command.ExecuteNonQueryAsync(cancellationToken) != 1) throw new InvalidOperationException("key_epoch_conflict");await using var peers=connection.CreateCommand();peers.Transaction=(SqliteTransaction)transaction;peers.CommandText="UPDATE sync_peers SET authenticated_epoch=$to WHERE authenticated_epoch=$from AND revoked_at IS NULL";Add(peers,"$to",toEpoch);Add(peers,"$from",fromEpoch);await peers.ExecuteNonQueryAsync(cancellationToken);await transaction.CommitAsync(cancellationToken);
        }
        finally { _writer.Release(); }
    }

    private async Task<SqliteConnection> OpenAsync(CancellationToken cancellationToken)
    {
        var connection = new SqliteConnection(_connectionString); await connection.OpenAsync(cancellationToken);
        await ExecuteAsync(connection, null, "PRAGMA foreign_keys=ON; PRAGMA busy_timeout=5000;", cancellationToken); return connection;
    }

    private static async Task ExecuteAsync(SqliteConnection connection, SqliteTransaction? transaction, string sql, CancellationToken ct)
    { await using var command = connection.CreateCommand(); command.Transaction = transaction; command.CommandText = sql; await command.ExecuteNonQueryAsync(ct); }

    private static async Task EnsureSourceAppAsync(SqliteConnection connection, SqliteTransaction transaction, string id, string now, CancellationToken ct)
    {
        await using var command = connection.CreateCommand(); command.Transaction = transaction;
        command.CommandText = "INSERT INTO clipboard_apps(id,name,platform,created_at,updated_at) VALUES($id,$name,'windows',$now,$now) ON CONFLICT(id) DO UPDATE SET updated_at=excluded.updated_at";
        Add(command, "$id", id); Add(command, "$name", Path.GetFileNameWithoutExtension(id)); Add(command, "$now", now); await command.ExecuteNonQueryAsync(ct);
    }

    private static async Task<long> AllocateSenderSequenceAsync(SqliteConnection connection, SqliteTransaction transaction, CancellationToken ct)
    {
        await using var command = connection.CreateCommand(); command.Transaction = transaction;
        command.CommandText = "UPDATE sync_state SET sender_seq_high_water=sender_seq_high_water+1,updated_at=$now WHERE singleton_id=1 RETURNING sender_seq_high_water";
        Add(command, "$now", Rfc3339Milliseconds.Now()); return Convert.ToInt64(await command.ExecuteScalarAsync(ct));
    }
    private static async Task<long> PeekNextSenderSequenceAsync(SqliteConnection connection,SqliteTransaction transaction,CancellationToken ct){await using var command=connection.CreateCommand();command.Transaction=transaction;command.CommandText="SELECT sender_seq_high_water+1 FROM sync_state WHERE singleton_id=1";return Convert.ToInt64(await command.ExecuteScalarAsync(ct));}

    private static async Task InsertOutboxAsync(SqliteConnection connection, SqliteTransaction transaction, string syncKey, string revision, long senderSeq, PendingOutboxEvent value, string now, CancellationToken ct)
    {
        await using var command = connection.CreateCommand(); command.Transaction = transaction;
        command.CommandText = "INSERT INTO sync_outbox(event_id,space_id,key_epoch,sender_seq,sync_key,lane,op_type,envelope,envelope_sha256,source_revision,created_at) VALUES($event,$space,$epoch,$seq,$key,$lane,$op,$envelope,$hash,$revision,$now) RETURNING id";
        Add(command, "$event", value.EventId); Add(command, "$space", value.SpaceId); Add(command, "$epoch", value.KeyEpoch); Add(command, "$seq", senderSeq); Add(command, "$key", syncKey); Add(command, "$lane", value.Lane);
        Add(command, "$op", value.OpType); Add(command, "$envelope", value.Envelope); Add(command, "$hash", value.EnvelopeSha256); Add(command, "$revision", revision); Add(command, "$now", now);
        var id = Convert.ToInt64(await command.ExecuteScalarAsync(ct));
        foreach (var target in value.Targets.Distinct(StringComparer.Ordinal))
        {
            await using var delivery = connection.CreateCommand(); delivery.Transaction = transaction;
            delivery.CommandText = "INSERT INTO sync_outbox_deliveries(outbox_id,target_scope,created_at,updated_at) VALUES($id,$target,$now,$now)";
            Add(delivery, "$id", id); Add(delivery, "$target", target); Add(delivery, "$now", now); await delivery.ExecuteNonQueryAsync(ct);
        }
    }

    private static async Task InsertBlobTransferAsync(SqliteConnection c,SqliteTransaction tx,PendingBlobTransfer b,CancellationToken ct)
    {
        await using var command=c.CreateCommand();command.Transaction=tx;command.CommandText="INSERT INTO sync_blob_transfers(transfer_id,space_id,key_epoch,sync_key,blob_id,plaintext_sha256,direction,source_kind,snapshot_file,quota_lease_id,plaintext_bytes,ciphertext_bytes,chunk_size,chunk_count,verified_ranges,state,updated_at) VALUES($id,$space,$epoch,$key,$blob,$hash,'upload','lan',$snapshot,$lease,$plain,$cipher,$chunk,$count,'','pending',$now)";Add(command,"$id",b.TransferId);Add(command,"$space",b.SpaceId);Add(command,"$epoch",b.KeyEpoch);Add(command,"$key",b.SyncKey);Add(command,"$blob",b.BlobId);Add(command,"$hash",b.PlaintextSha256);Add(command,"$snapshot",b.SnapshotFile);Add(command,"$lease",b.QuotaLeaseId);Add(command,"$plain",b.PlaintextBytes);Add(command,"$cipher",b.CiphertextBytes);Add(command,"$chunk",PurePaste.Sync.BlobStore.ChunkPlaintextBytes);Add(command,"$count",b.ChunkCount);Add(command,"$now",Rfc3339Milliseconds.Now());await command.ExecuteNonQueryAsync(ct);await using var fact=c.CreateCommand();fact.Transaction=tx;fact.CommandText="INSERT INTO sync_item_facts(space_id,key_epoch,sync_key,blob_local_ready,updated_at) VALUES($space,$epoch,$key,1,$now) ON CONFLICT(space_id,key_epoch,sync_key) DO UPDATE SET blob_local_ready=1,updated_at=excluded.updated_at";Add(fact,"$space",b.SpaceId);Add(fact,"$epoch",b.KeyEpoch);Add(fact,"$key",b.SyncKey);Add(fact,"$now",Rfc3339Milliseconds.Now());await fact.ExecuteNonQueryAsync(ct);
    }

    private static async Task InsertInboundBlobTransferAsync(SqliteConnection c,SqliteTransaction tx,EventRecord record,BlobPayload blob,string sourceKind,CancellationToken ct){await using var command=c.CreateCommand();command.Transaction=tx;command.CommandText="INSERT INTO sync_blob_transfers(transfer_id,space_id,key_epoch,sync_key,blob_id,plaintext_sha256,direction,source_kind,plaintext_bytes,ciphertext_bytes,chunk_size,chunk_count,verified_ranges,state,updated_at) VALUES($id,$space,$epoch,$key,$blob,$hash,'download',$source,$plain,0,$chunk,$count,'','pending',$now) ON CONFLICT(transfer_id) DO NOTHING";Add(command,"$id",record.EventId);Add(command,"$space",record.SpaceId);Add(command,"$epoch",record.KeyEpoch);Add(command,"$key",record.SyncKey);Add(command,"$blob",blob.BlobId);Add(command,"$hash",blob.PlaintextSha256Hex);Add(command,"$source",sourceKind);Add(command,"$plain",blob.PlaintextBytes);Add(command,"$chunk",blob.ChunkSize);Add(command,"$count",blob.ChunkCount);Add(command,"$now",Rfc3339Milliseconds.Now());await command.ExecuteNonQueryAsync(ct);}

    private static async Task<bool> IsSensitiveAsync(SqliteConnection c,SqliteTransaction tx,string key,CancellationToken ct){await using var command=c.CreateCommand();command.Transaction=tx;command.CommandText="SELECT is_sensitive FROM clipboard_items WHERE sync_key=$key AND deleted_at IS NULL";Add(command,"$key",key);var value=await command.ExecuteScalarAsync(ct);if(value is null)throw new InvalidOperationException("item_not_found");return Convert.ToInt32(value)!=0;}
    private static async Task<bool> HasRemoteDeleteEvidenceAsync(SqliteConnection c,SqliteTransaction tx,string key,string localDeviceId,CancellationToken ct)
    {
        await using var command=c.CreateCommand();command.Transaction=tx;command.CommandText="""
          SELECT EXISTS(SELECT 1 FROM clipboard_items WHERE sync_key=$key AND content_device_id<>$device)
              OR EXISTS(SELECT 1 FROM sync_item_facts WHERE sync_key=$key AND hub_acked_seq IS NOT NULL)
              OR EXISTS(SELECT 1 FROM sync_item_peer_facts WHERE sync_key=$key)
              OR EXISTS(SELECT 1 FROM sync_outbox WHERE sync_key=$key);
          """;Add(command,"$key",key);Add(command,"$device",localDeviceId);return Convert.ToInt32(await command.ExecuteScalarAsync(ct))!=0;
    }

    private static async Task<string> ReadSourceRevisionAsync(SqliteConnection c,SqliteTransaction tx,string key,CancellationToken ct){await using var command=c.CreateCommand();command.Transaction=tx;command.CommandText="SELECT source_revision FROM clipboard_items WHERE sync_key=$key";Add(command,"$key",key);return Convert.ToString(await command.ExecuteScalarAsync(ct))??throw new InvalidOperationException("item_not_found");}

    private static List<string> Tokenize(string? query) => string.IsNullOrWhiteSpace(query) ? [] : query.Normalize().Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries).ToList();
    private static string EscapeLike(string value) => value.Replace("\\", "\\\\").Replace("%", "\\%").Replace("_", "\\_");
    private static ClipboardListItem ReadListItem(SqliteDataReader r) => new(r.GetString(0),r.GetString(1),r.GetString(2),r.IsDBNull(3)?null:r.GetString(3),r.GetString(4),r.IsDBNull(5)?null:r.GetString(5),r.GetString(6),r.IsDBNull(7)?null:r.GetInt64(7),r.IsDBNull(8)?null:r.GetInt32(8),r.IsDBNull(9)?null:r.GetInt32(9),r.IsDBNull(10)?null:r.GetString(10),r.GetInt32(11),r.GetBoolean(12),r.GetBoolean(13),r.GetBoolean(14),r.IsDBNull(15)?null:r.GetString(15),r.GetString(16),r.GetString(17),r.IsDBNull(18)?null:r.GetString(18));

    private static async Task<bool?> ReadReceiptAsync(SqliteConnection c, SqliteTransaction tx, EventRecord r, CancellationToken ct)
    {
        await using var command = c.CreateCommand(); command.Transaction = tx;
        command.CommandText = "SELECT key_epoch,event_id,envelope_sha256 FROM sync_inbound_receipts WHERE space_id=$space AND sender_device_id=$sender AND sender_seq=$seq";
        Add(command,"$space",r.SpaceId);Add(command,"$sender",r.SenderDeviceId);Add(command,"$seq",r.SenderSeq);
        await using var reader=await command.ExecuteReaderAsync(ct); if(!await reader.ReadAsync(ct)) return null;
        return reader.GetInt64(0)==r.KeyEpoch && reader.GetString(1)==r.EventId && reader.GetString(2)==r.EnvelopeSha256;
    }

    private static async Task<bool> ApplyItemLwwAsync(SqliteConnection c,SqliteTransaction tx,EventRecord record,ItemPayload p,CancellationToken ct)
    {
        if(!await RemoteWinsAsync(c,tx,p.Id,p.MetaUpdatedAt,p.UpdatedByDeviceId,p.DeletedAt,ct))return false;if(p.SourceApp is not null){await using var app=c.CreateCommand();app.Transaction=tx;app.CommandText="INSERT INTO clipboard_apps(id,name,icon_hash,accent_start,accent_end,platform,created_at,updated_at) VALUES($id,$name,$hash,$start,$end,'windows',$now,$now) ON CONFLICT(id) DO UPDATE SET name=excluded.name,icon_hash=excluded.icon_hash,accent_start=excluded.accent_start,accent_end=excluded.accent_end,updated_at=excluded.updated_at";Add(app,"$id",p.SourceApp.Id);Add(app,"$name",p.SourceApp.Name);Add(app,"$hash",p.SourceApp.IconHash);Add(app,"$start",p.SourceApp.AccentStart);Add(app,"$end",p.SourceApp.AccentEnd);Add(app,"$now",record.CreatedAt);await app.ExecuteNonQueryAsync(ct);}
        await using var command=c.CreateCommand();command.Transaction=tx;command.CommandText="""
          INSERT INTO clipboard_items(id,sync_key,kind,sub_kind,group_id,source_app_id,source_revision,content_device_id,content_device_name,updated_by_device_id,content,rich_content,content_hash,summary,text_char_count,search_text,file_types,size_bytes,width,height,use_count,is_favorite,is_pinned,is_sensitive,note,blob_id,remote_file_state,platform,created_at,updated_at,meta_updated_at,deleted_at)
          VALUES($id,$id,$kind,$sub,$group,$app,$revision,$contentDevice,$contentName,$updatedBy,$content,$rich,$hash,$summary,$chars,$search,$types,$size,$width,$height,$uses,$favorite,$pinned,$sensitive,$note,$blob,$remote,$platform,$created,$updated,$meta,$deleted)
          ON CONFLICT(sync_key) DO UPDATE SET kind=excluded.kind,sub_kind=excluded.sub_kind,group_id=excluded.group_id,source_app_id=excluded.source_app_id,source_revision=excluded.source_revision,content_device_name=excluded.content_device_name,updated_by_device_id=excluded.updated_by_device_id,content=excluded.content,rich_content=excluded.rich_content,content_hash=excluded.content_hash,summary=excluded.summary,text_char_count=excluded.text_char_count,search_text=excluded.search_text,file_types=excluded.file_types,size_bytes=excluded.size_bytes,width=excluded.width,height=excluded.height,use_count=excluded.use_count,is_favorite=excluded.is_favorite,is_pinned=excluded.is_pinned,is_sensitive=excluded.is_sensitive,note=excluded.note,blob_id=excluded.blob_id,remote_file_state=excluded.remote_file_state,updated_at=excluded.updated_at,meta_updated_at=excluded.meta_updated_at,deleted_at=excluded.deleted_at;
          """;
        Add(command,"$id",p.Id);Add(command,"$kind",p.Kind);Add(command,"$sub",p.SubKind);Add(command,"$group",p.GroupId);Add(command,"$app",p.SourceApp?.Id);Add(command,"$revision",record.SourceRevision);Add(command,"$contentDevice",p.ContentDeviceId);Add(command,"$contentName",p.ContentDeviceName);Add(command,"$updatedBy",p.UpdatedByDeviceId);Add(command,"$content",p.Content);Add(command,"$rich",p.RichContent);Add(command,"$hash",p.ContentHash);Add(command,"$summary",p.Summary);Add(command,"$chars",p.TextCharCount);Add(command,"$search",p.SearchText);Add(command,"$types",p.FileTypes);Add(command,"$size",p.SizeBytes);Add(command,"$width",p.Width);Add(command,"$height",p.Height);Add(command,"$uses",p.UseCount);Add(command,"$favorite",p.IsFavorite?1:0);Add(command,"$pinned",p.IsPinned?1:0);Add(command,"$sensitive",p.IsSensitive?1:0);Add(command,"$note",p.Note);Add(command,"$blob",p.Blob?.BlobId);Add(command,"$remote",p.Blob is null?null:"pending");Add(command,"$platform",p.Platform);Add(command,"$created",p.CreatedAt);Add(command,"$updated",p.UpdatedAt);Add(command,"$meta",p.MetaUpdatedAt);Add(command,"$deleted",p.DeletedAt);await command.ExecuteNonQueryAsync(ct);return true;
    }

    private static Task<bool> ApplyMetaLwwAsync(SqliteConnection c,SqliteTransaction tx,string key,UpdateMetaPayload p,CancellationToken ct)=>ApplyMetaLwwAsync(c,tx,key,p.UpdatedByDeviceId,p.MetaUpdatedAt,p.Changes,ct);
    private static async Task<bool> ApplyMetaLwwAsync(SqliteConnection c,SqliteTransaction tx,string key,string updatedBy,string metaUpdatedAt,IReadOnlyDictionary<string,JsonElement> changes,CancellationToken ct){if(!await RemoteWinsAsync(c,tx,key,metaUpdatedAt,updatedBy,null,ct))return false;var assignments=string.Join(',',changes.Keys.Select(k=>$"{k}=${k}"));await using var command=c.CreateCommand();command.Transaction=tx;command.CommandText=$"UPDATE clipboard_items SET {assignments},updated_by_device_id=$device,meta_updated_at=$meta WHERE sync_key=$key";foreach(var change in changes)Add(command,"$"+change.Key,JsonValue(change.Value));Add(command,"$device",updatedBy);Add(command,"$meta",metaUpdatedAt);Add(command,"$key",key);return await command.ExecuteNonQueryAsync(ct)==1;}
    private static async Task<bool> ApplyDeleteLwwAsync(SqliteConnection c,SqliteTransaction tx,string key,DeleteItemPayload p,CancellationToken ct){if(!await RemoteWinsAsync(c,tx,key,p.MetaUpdatedAt,p.UpdatedByDeviceId,p.DeletedAt,ct))return false;await using var command=c.CreateCommand();command.Transaction=tx;command.CommandText="UPDATE clipboard_items SET deleted_at=$deleted,meta_updated_at=$meta,updated_by_device_id=$device WHERE sync_key=$key";Add(command,"$deleted",p.DeletedAt);Add(command,"$meta",p.MetaUpdatedAt);Add(command,"$device",p.UpdatedByDeviceId);Add(command,"$key",key);return await command.ExecuteNonQueryAsync(ct)==1;}
    private static async Task<bool> ApplyGroupLwwAsync(SqliteConnection c,SqliteTransaction tx,GroupPayload g,CancellationToken ct){await using var command=c.CreateCommand();command.Transaction=tx;command.CommandText="INSERT INTO clipboard_groups(id,name,icon,is_hidden,sort_order,created_at,updated_at,deleted_at) VALUES($id,$name,$icon,$hidden,$sort,$created,$updated,$deleted) ON CONFLICT(id) DO UPDATE SET name=excluded.name,icon=excluded.icon,is_hidden=excluded.is_hidden,sort_order=excluded.sort_order,updated_at=excluded.updated_at,deleted_at=excluded.deleted_at WHERE excluded.updated_at>clipboard_groups.updated_at OR (excluded.updated_at=clipboard_groups.updated_at AND excluded.deleted_at IS NOT NULL AND clipboard_groups.deleted_at IS NULL)";Add(command,"$id",g.Id);Add(command,"$name",g.Name);Add(command,"$icon",g.Icon);Add(command,"$hidden",g.IsHidden?1:0);Add(command,"$sort",g.SortOrder);Add(command,"$created",g.CreatedAt);Add(command,"$updated",g.UpdatedAt);Add(command,"$deleted",g.DeletedAt);return await command.ExecuteNonQueryAsync(ct)>0;}
    private static Task<bool> ApplyGroupDeleteAsync(SqliteConnection c,SqliteTransaction tx,string key,DeleteGroupPayload p,CancellationToken ct)=>ApplyGroupLwwAsync(c,tx,p.Group,ct);
    private static async Task<bool> ApplyLegacyGroupDeleteAsync(SqliteConnection c,SqliteTransaction tx,string key,LegacyDeleteGroupPayload p,CancellationToken ct){await using var command=c.CreateCommand();command.Transaction=tx;command.CommandText="INSERT INTO clipboard_groups(id,name,icon,is_hidden,sort_order,created_at,updated_at,deleted_at) VALUES($id,'已删除分组','',1,0,$deleted,$deleted,$deleted) ON CONFLICT(id) DO UPDATE SET updated_at=excluded.updated_at,deleted_at=excluded.deleted_at WHERE excluded.updated_at>clipboard_groups.updated_at OR (excluded.updated_at=clipboard_groups.updated_at AND clipboard_groups.deleted_at IS NULL)";Add(command,"$id",key);Add(command,"$deleted",p.DeletedAt);return await command.ExecuteNonQueryAsync(ct)>0;}
    private static async Task<bool> RemoteWinsAsync(SqliteConnection c,SqliteTransaction tx,string key,string meta,string device,string? deleted,CancellationToken ct){await using var command=c.CreateCommand();command.Transaction=tx;command.CommandText="SELECT meta_updated_at,updated_by_device_id,deleted_at FROM clipboard_items WHERE sync_key=$key";Add(command,"$key",key);await using var r=await command.ExecuteReaderAsync(ct);if(!await r.ReadAsync(ct))return true;var cmp=string.CompareOrdinal(meta,r.GetString(0));if(cmp==0)cmp=string.CompareOrdinal(device,r.GetString(1));if(cmp==0&&deleted is not null&&r.IsDBNull(2))cmp=1;return cmp>0;}
    private static object? JsonValue(JsonElement value)=>value.ValueKind switch{JsonValueKind.Null=>null,JsonValueKind.True=>1,JsonValueKind.False=>0,JsonValueKind.Number when value.TryGetInt64(out var n)=>n,JsonValueKind.String=>value.GetString(),_=>throw new InvalidDataException("invalid_meta_change")};

    private static async Task EnsureItemFactsAsync(SqliteConnection c,SqliteTransaction tx,EventRecord r,CancellationToken ct){if(r.OpType is "upsert_group" or "delete_group")return;await using var command=c.CreateCommand();command.Transaction=tx;command.CommandText="INSERT INTO sync_item_facts(space_id,key_epoch,sync_key,updated_at) VALUES($space,$epoch,$key,$now) ON CONFLICT(space_id,key_epoch,sync_key) DO UPDATE SET updated_at=excluded.updated_at";Add(command,"$space",r.SpaceId);Add(command,"$epoch",r.KeyEpoch);Add(command,"$key",r.SyncKey);Add(command,"$now",Rfc3339Milliseconds.Now());await command.ExecuteNonQueryAsync(ct);}

    private static void Add(SqliteCommand command, string name, object? value) => command.Parameters.AddWithValue(name, value ?? DBNull.Value);
    public ValueTask DisposeAsync() { _writer.Dispose(); SqliteConnection.ClearAllPools(); return ValueTask.CompletedTask; }
}
